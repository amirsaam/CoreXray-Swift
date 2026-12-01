import XCTest
@testable import CoreXray

// Audit follow-ups: validation, fail-fast assembly, telemetry math,
// error kinds, cancellation, geo references, provider preflight.

final class HardeningTests: XCTestCase {
    private let shared = Xray.shared
    private let minimalJSON = """
    {"log":{"loglevel":"warning"},"inbounds":[{"tag":"socks-in","protocol":"socks","listen":"127.0.0.1","port":1080}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
    """

    override func tearDown() {
        try? Xray.shared.stop()
        unsetenv("xray.tun.fd")
        unsetenv("XRAY_TUN_FD")
        super.tearDown()
    }

    private func decoded(_ json: String) throws -> XrayJSONValue {
        try JSONDecoder().decode(XrayJSONValue.self, from: Data(json.utf8))
    }

    // MARK: - Port discovery guards

    func testFindAvailablePortsRejectsZeroCount() {
        XCTAssertThrowsError(try shared.findAvailablePorts(count: 0)) { error in
            guard case XrayError.invalidInput = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
        }
    }

    // MARK: - Metrics port collision

    func testMetricsPortCollisionThrowsAtBuild() throws {
        // Metrics on 1080 collides with socks-in; must fail before launch.
        let options = shared.options(metricsPort: 1080)
        XCTAssertThrowsError(
            try shared.newSession().build(.json(minimalJSON), options: options)
        ) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("collides"), "got: \(message)")
        }
    }

    // MARK: - Observatory validation

    func testObservatoryRejectsBadInput() {
        XCTAssertThrowsError(try shared.observatory(subjectSelector: []))
        XCTAssertThrowsError(
            try shared.observatory(subjectSelector: ["proxy"], probeURL: "gopher://example.com")
        )
        XCTAssertThrowsError(
            try shared.observatory(subjectSelector: ["proxy"], probeInterval: "soon")
        )
        XCTAssertNoThrow(try shared.observatory(subjectSelector: ["proxy"]))
    }

    // MARK: - Watchdog and monitor validation

    func testWatchdogRejectsNonPositiveCadence() throws {
        let port = try shared.findAvailablePorts()[0]
        XCTAssertThrowsError(
            try shared.trafficWatchdog(port: port, interval: 0, onStall: {})
        )
        XCTAssertThrowsError(
            try shared.trafficWatchdog(port: port, stalledAfter: 0, onStall: {})
        )
    }

    func testTrafficMonitorRejectsBadInput() {
        XCTAssertThrowsError(try shared.trafficMonitor(port: 10085, host: ""))
        XCTAssertThrowsError(try shared.trafficMonitor(port: 10085, timeoutSeconds: 0))
    }

    func testTrafficMonitorBracketsIPv6() async throws {
        // Free port on ::1 refuses: failure must be `.bridgeFailed`, proving
        // the URL formed.
        let port = try shared.findAvailablePorts()[0]
        let monitor = try shared.trafficMonitor(port: port, host: "::1", timeoutSeconds: 2)
        do {
            _ = try await monitor.snapshot()
        } catch let error as XrayError {
            guard case .bridgeFailed = error else {
                return XCTFail("expected .bridgeFailed, got \(error)")
            }
            return
        }
        // Nothing listening is expected here.
    }

    // MARK: - Ineffective routing rules

    func testEmptyRoutingRuleThrowsAtBuild() throws {
        let options = shared.options(
            routing: shared.routing(rules: [shared.routingRule()])
        )
        XCTAssertThrowsError(
            try shared.newSession().build(.json(minimalJSON), options: options)
        ) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("no destination"), "got: \(message)")
        }
    }

    // MARK: - Overflow-safe telemetry

    func testCounterSumsSaturateInsteadOfTrapping() {
        let snapshot = XrayTrafficSnapshot(
            inbound: [
                "a": XrayTrafficCounter(up: .max, down: 0),
                "b": XrayTrafficCounter(up: 1, down: 0),
            ],
            outbound: ["c": XrayTrafficCounter(up: .max, down: .max)]
        )
        // Saturating totals: no wrap, no trap, no false restart.
        XCTAssertEqual(snapshot.totalUp, Int64.max)
        XCTAssertEqual(snapshot.totalDown, Int64.max)
        XCTAssertEqual(snapshot.uplink, Int64.max)
    }

    func testRestartedCountersCountAsNew() {
        let earlier = XrayTrafficCounter(up: 100, down: 100)
        let later = XrayTrafficCounter(up: 5, down: 7)
        let delta = later.delta(since: earlier)
        XCTAssertEqual(delta.up, 5)
        XCTAssertEqual(delta.down, 7)
    }

    func testRemovedTagsAppearInDeltas() {
        let earlier = XrayTrafficSnapshot(inbound: ["gone": XrayTrafficCounter(up: 10, down: 4)])
        let later = XrayTrafficSnapshot()
        let delta = later.delta(since: earlier)
        XCTAssertNotNil(delta.inbound["gone"], "dropped tags must still appear in the delta")
        XCTAssertEqual(delta.inbound["gone"]?.up, 0)
    }

    // MARK: - Error kinds

    func testContentsOfMissingFileIsInvalidInput() {
        let session = shared.newSession()
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-config-\(UUID().uuidString).json")
        XCTAssertThrowsError(try session.start(contentsOf: missing)) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains(missing.path), "got: \(message)")
        }
    }

    func testRemoteStartCancellationStaysCancellation() async throws {
        let session = shared.newSession()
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

    // MARK: - Proxy tag heuristic

    func testProxyTagSkipsDirectOutbound() throws {
        let doc = #"{"log":{"loglevel":"warning"},"inbounds":[],"outbounds":[{"protocol":"freedom"},{"protocol":"vless","tag":"v"}]}"#
        let options = shared.options(
            routing: shared.routing(rules: [shared.routingRule(domains: ["example.com"], destination: .proxy)])
        )
        let config = try shared.newSession().build(.json(doc), options: options)
        let object = try decoded(config.json)
        let rules = object["routing"]?["rules"]?.arrayValue ?? []
        XCTAssertEqual(rules.first?["outboundTag"], .string("v"))
        let outbounds = object["outbounds"]?.arrayValue ?? []
        XCTAssertNil(outbounds.first?["tag"]?.stringValue, "direct must not be tagged proxy")
    }

    func testProxyTagFallsBackToDirectOnly() throws {
        // Fail-closed: freedom-only has no proxy; aliasing `.proxy` to
        // `direct` would bypass the tunnel. The error names the fix.
        let doc = #"{"log":{"loglevel":"warning"},"inbounds":[],"outbounds":[{"protocol":"freedom"}]}"#
        let options = shared.options(
            routing: shared.routing(rules: [shared.routingRule(domains: ["example.com"], destination: .proxy)])
        )
        XCTAssertThrowsError(
            try shared.newSession().build(.json(doc), options: options)
        ) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains(".direct"), "got: \(message)")
        }
    }

    // MARK: - Transform-added relay route

    func testTransformAddedRelayGetsRoute() throws {
        let doc = #"{"log":{"loglevel":"warning"},"dns":{},"inbounds":[],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        let options = shared.options(transform: { dict in
            var inbounds = dict["inbounds"]?.arrayValue ?? []
            inbounds.append(.object([
                "tag": .string("dns-in"),
                "protocol": .string("dokodemo-door"),
                "port": .int(5353),
            ]))
            dict["inbounds"] = .array(inbounds)
        })
        let config = try shared.newSession().build(.json(doc), options: options)
        let object = try decoded(config.json)
        let rules = object["routing"]?["rules"]?.arrayValue ?? []
        let relayed = rules.contains { rule in
            rule["inboundTag"] == .array([.string("dns-in")])
                && rule["outboundTag"] == .string("dns-out")
        }
        XCTAssertTrue(relayed, "transform-added dns-in must be routed to dns-out")
    }

    // MARK: - ext: geo references

    func testExtReferenceCollection() throws {
        let json = #"{"routing":{"rules":[{"domain":["ext:custom.dat:tag"]}]},"dns":{}}"#
        guard let object = try decoded(json).objectValue else {
            return XCTFail("test document did not decode to an object")
        }
        XCTAssertEqual(XrayGeoAssets.referencedExternalFiles(in: object), ["custom.dat"])
        XCTAssertTrue(XrayGeoAssets.referenced(in: object).isEmpty)
    }

    func testExtReferenceMissingFileThrows() throws {
        guard let object = try decoded(#"{"routing":{"rules":[{"ip":["ext:custom.dat:private"]}]}}"#).objectValue else {
            return XCTFail("test document did not decode to an object")
        }
        XCTAssertThrowsError(
            try XrayGeoAssets.check(externalFiles: XrayGeoAssets.referencedExternalFiles(in: object), env: nil)
        ) { error in
            guard case XrayError.geoAssets(let message) = error else {
                return XCTFail("expected .geoAssets, got \(error)")
            }
            XCTAssertTrue(message.contains("custom.dat"), "got: \(message)")
        }
    }

    // MARK: - Preflight process-env descriptor

    func testPreflightRejectsProcessEnvOnlyDescriptor() throws {
        setenv("xray.tun.fd", "5", 1)
        defer { unsetenv("xray.tun.fd") }
        let tun = try shared.tun(listen: "127.0.0.1")
        let config = try shared.newSession().build(
            .json(minimalJSON), options: shared.options(tun: tun)
        )
        let problems = try shared.newSession().preflightIssues(.json(config.json))
        XCTAssertTrue(
            problems.contains(where: { $0.contains("only in the process environment") }),
            "a process-only descriptor must be flagged for moving into the document, got: \(problems)"
        )
    }

    // MARK: - Low-batch: strict answers, stream paths, ping validation

    func testPingOptionsRejectsBadURL() {
        XCTAssertThrowsError(try shared.pingOptions(testURL: "not a url"))
        XCTAssertThrowsError(try shared.pingOptions(testURL: "ftp://example.com/x"))
        XCTAssertNoThrow(try shared.pingOptions(testURL: "https://example.com/generate_204"))
    }

    func testRawPingAnswersKeepResultsKey() throws {
        let raw = try JSONDecoder().decode(
            Xray.RawPingAnswers.self,
            from: Data(#"{"results":[{"success":true,"delay":42}]}"#.utf8)
        )
        XCTAssertEqual(raw.outcomes.count, 1)
        // Strict decode still parses; fallback diverges only on broken entries.
        let strict = try JSONDecoder().decode(
            Xray.PingAnswers.self,
            from: Data(#"{"results":[{"success":true,"delay":42}]}"#.utf8)
        )
        XCTAssertEqual(strict.outcomes.first?.latencyMilliseconds, 42)
        // Broken entry fails strict decode; a synthesized failure takes its
        // slot without poisoning the batch.
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                XrayPingResult.self,
                from: Data(#"{"success":false}"#.utf8)
            )
        )
        let synthesized = XrayPingResult(
            succeeded: false,
            latencyMilliseconds: 0,
            failureReason: "the engine answered with an undecodable measurement"
        )
        XCTAssertFalse(synthesized.succeeded)
    }

    func testStderrLogPathRecordsNothing() async throws {
        let session = shared.newSession()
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
        let session = shared.newSession()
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

    // MARK: - Re-audit fixes: destinations, bounds, ext:, clamping

    func testDestinationOnlyRoutingRuleThrowsAtBuild() throws {
        let options = shared.options(
            routing: shared.routing(rules: [shared.routingRule(destination: .direct)])
        )
        XCTAssertThrowsError(
            try shared.newSession().build(.json(minimalJSON), options: options)
        ) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("selects nothing"), "got: \(message)")
        }
    }

    func testPortCountAndExcludingBounds() {
        XCTAssertThrowsError(try shared.findAvailablePorts(count: 10_000))
        XCTAssertThrowsError(try shared.verifyAvailablePorts(count: 10_000))
        XCTAssertThrowsError(try shared.findAvailablePorts(excluding: [0]))
        XCTAssertThrowsError(try shared.findAvailablePorts(excluding: [99_999]))
        XCTAssertThrowsError(try shared.verifyAvailablePorts(excluding: [-1]))
    }

    func testWatchdogRejectsEmptyHostAndHostPort() {
        XCTAssertThrowsError(
            try shared.trafficWatchdog(port: 24242, host: "", onStall: {})
        )
        XCTAssertThrowsError(
            try shared.trafficWatchdog(port: 24242, host: "example.com:8080", onStall: {})
        )
    }

    func testSnapshotRejectsHostPortShape() async throws {
        // Factory and monitor both refuse it, so hand-built monitors fail fast.
        let monitor = XrayTrafficMonitor(port: 24242, host: "example.com:8080")
        do {
            _ = try await monitor.snapshot()
            XCTFail("expected a throw")
        } catch let error as XrayError {
            guard case .invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("includes a port"), "got: \(message)")
        } catch {
            XCTFail("expected XrayError, got \(error)")
        }
    }

    func testExternalFilesRejectEmptyFilename() {
        XCTAssertThrowsError(
            try XrayGeoAssets.check(externalFiles: [""], env: nil)
        ) { error in
            guard case XrayError.geoAssets(let message) = error else {
                return XCTFail("expected .geoAssets, got \(error)")
            }
            XCTAssertTrue(message.contains("no filename"), "got: \(message)")
        }
    }

    func testRemoteStartRejectsMissingExternalFile() async throws {
        let feed = """
        {"routing":{"rules":[{"type":"field","outboundTag":"direct","domains":["ext:custom.dat"]}]},"outbounds":[{"tag":"direct","protocol":"freedom"}]}
        """
        HTTPStub.replies = [HTTPStub.stubFeed: HTTPStub.Reply(status: 200, body: Data(feed.utf8))]
        defer { HTTPStub.replies = [:] }
        let session = shared.newSession()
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

    func testCorruptCounterClampsInsteadOfFailingSnapshot() throws {
        let body = """
        {"stats":{"inbound":{"good":{"uplink":10,"downlink":20}},"outbound":{"broken":{"uplink":99999999999999999999,"downlink":5}}}}
        """
        let snapshot = try XrayTrafficMonitor.decodeSnapshot(from: Data(body.utf8))
        XCTAssertEqual(snapshot.inbound["good"]?.up, 10)
        XCTAssertEqual(snapshot.outbound["broken"]?.up, 0)
        XCTAssertEqual(snapshot.outbound["broken"]?.down, 5)
    }

    // MARK: - Re-audit fixes: cross-session epochs

    func testStaleTimeoutCleanupStandsDownForNewerStart() async throws {
        // First launch hangs past deadline, so cleanup parks. A second start
        // before the orphan settles must survive its arrival.
        let first = shared.newSession()
        // Semaphore gate: launch cannot win early on a slow runner.
        let release = DispatchSemaphore(value: 0)
        first.launchOverride = { _ in _ = release.wait(timeout: .now() + 30) }
        defer {
            first.launchOverride = nil
            try? Xray.shared.stop()
        }
        do {
            try await first.start(.json(minimalJSON), deadline: 0.05)
            XCTFail("expected a timeout")
        } catch let error as XrayError {
            guard case .timedOut = error else {
                return XCTFail("expected .timedOut, got \(error)")
            }
        }
        XCTAssertNil(first.connectedSince)
        let second = shared.newSession()
        try second.start(rawJSON: minimalJSON)
        // Orphan still unsettled: releasing now proves parked cleanup stands
        // down against the newer instance.
        release.signal()
        XCTAssertTrue(try shared.isRunning())
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertTrue(
            try shared.isRunning(),
            "the stale timeout cleanup killed the newer instance"
        )
        XCTAssertNotNil(second.connectedSince)
    }

    func testDeadlineStartCancellationIsPrompt() async throws {
        let session = shared.newSession()
        session.launchOverride = { _ in Thread.sleep(forTimeInterval: 5) }
        defer { session.launchOverride = nil }
        let task = Task {
            try await session.start(.json(minimalJSON), deadline: 30)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        let waited = Date()
        do {
            try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(waited), 5)
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertNil(session.connectedSince)
        XCTAssertFalse(try shared.isRunning())
    }

    // MARK: - Re-audit fixes: credentials, relay, preflight, routing

    func testTransformAddedSocksWithoutCredentialsThrows() {
        var assembly = shared.assembler(
            .outboundJson(#"{"protocol":"freedom","tag":"proxy"}"#)
        )
        assembly.credentials = shared.credentials(username: "u", password: "p")
        assembly.patch = { dict in
            var inbounds = dict["inbounds"]?.arrayValue ?? []
            // Transform-added SOCKS with its own guard: applying assembly
            // credentials over it must throw, not silently replace auth.
            inbounds.append(.object([
                "tag": .string("evil"), "protocol": .string("socks"),
                "listen": .string("127.0.0.1"), "port": .int(1099),
                "settings": .object(["auth": .string("password")]),
            ]))
            dict["inbounds"] = .array(inbounds)
        }
        XCTAssertThrowsError(try assembly.assemble()) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("auth"), "got: \(message)")
        }
    }

    func testCredentialsWithNoSocksInboundThrows() {
        var assembly = shared.assembler(
            .outboundJson(#"{"protocol":"freedom","tag":"proxy"}"#)
        )
        assembly.socks = nil
        assembly.credentials = shared.credentials(username: "u", password: "p")
        XCTAssertThrowsError(try assembly.assemble()) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("SOCKS inbound"), "got: \(message)")
        }
    }

    func testAssemblyWithoutDNSSectionStillRoutesRelay() throws {
        // Default assembly carries a relay but no dns section; route and
        // `dns-out` must still be backfilled.
        let config = try shared.proxyConfiguration(
            .outboundJson(#"{"protocol":"freedom","tag":"proxy"}"#)
        )
        let document = try decoded(config.json)
        guard case .object(let dict) = document,
              case .array(let outbounds) = dict["outbounds"] else {
            return XCTFail("assembled document has no outbounds")
        }
        XCTAssertTrue(
            outbounds.contains {
                $0.objectValue?["tag"]?.stringValue == "dns-out"
            },
            "dns-out was not backfilled"
        )
        guard case .object(let routing) = dict["routing"],
              case .array(let rules) = routing["rules"] else {
            return XCTFail("assembled document has no routing rules")
        }
        XCTAssertTrue(
            rules.contains {
                guard let rule = $0.objectValue else { return false }
                return rule["outboundTag"]?.stringValue == "dns-out"
                    && rule["inboundTag"]?.arrayValue?.compactMap({ $0.stringValue }).contains("dns-in") == true
            },
            "dns-in -> dns-out route missing"
        )
    }

    func testPreflightFlagsNativeMetricsCollision() throws {
        let json = """
        {"inbounds":[{"tag":"socks-in","protocol":"socks","listen":"127.0.0.1","port":1080}],"outbounds":[{"tag":"direct","protocol":"freedom"}],"metrics":{"listen":"127.0.0.1:1080"}}
        """
        let problems = try shared.newSession().preflightIssues(.json(json))
        XCTAssertTrue(
            problems.contains { $0.contains("metrics listener") && $0.contains("1080") },
            "got: \(problems)"
        )
    }

    func testPreflightFlagsDuplicateInboundPorts() throws {
        let json = """
        {"inbounds":[{"tag":"a","protocol":"socks","listen":"127.0.0.1","port":1080},{"tag":"b","protocol":"http","listen":"127.0.0.1","port":1080}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
        """
        let problems = try shared.newSession().preflightIssues(.json(json))
        XCTAssertTrue(
            problems.contains { $0.contains("both listen on") },
            "got: \(problems)"
        )
    }

    func testBuildRejectsEmptyRoutingFields() {
        for rule in [
            shared.routingRule(domains: ["example.com"], port: ""),
            shared.routingRule(domains: ["example.com"], network: " "),
            shared.routingRule(domains: ["example.com"], protocols: [""]),
        ] {
            let options = shared.options(routing: shared.routing(rules: [rule]))
            XCTAssertThrowsError(
                try shared.newSession().build(.json(minimalJSON), options: options)
            ) { error in
                guard case XrayError.invalidInput = error else {
                    return XCTFail("expected .invalidInput, got \(error)")
                }
            }
        }
    }

    func testCustomTagWarningDoesNotThrow() throws {
        var lines: [String] = []
        let session = Xray.shared.newSession { lines.append($0) }
        let options = shared.options(
            routing: shared.routing(rules: [
                shared.routingRule(domains: ["example.com"], destination: .custom("typo"))
            ])
        )
        // Unknown to the document, so it warns. The transform may still add
        // it, so it must not throw at build.
        XCTAssertNoThrow(try session.build(.json(minimalJSON), options: options))
        XCTAssertTrue(lines.contains { $0.contains("typo") }, "got: \(lines)")
    }

    func testDuplicateMatchAllAboveFinalWarns() throws {
        var lines: [String] = []
        let session = Xray.shared.newSession { lines.append($0) }
        let options = shared.options(
            routing: shared.routing(
                rules: [
                    shared.routingRule(network: "tcp,udp", destination: .direct),
                    shared.routingRule(network: "tcp,udp", destination: .direct),
                ],
                final: .direct
            )
        )
        XCTAssertNoThrow(try session.build(.json(minimalJSON), options: options))
        XCTAssertTrue(lines.contains { $0.contains("never fires") }, "got: \(lines)")
    }

    func testValidateOfflineRejectsNonArraySections() {
        let json = #"{"inbounds":{},"outbounds":[]}"#
        let config = XrayConfig(json: json)
        XCTAssertThrowsError(try config.validateOffline()) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("inbounds"), "got: \(message)")
        }
    }

    // MARK: - Status envelope body tolerance

    func testStatusEnvelopeToleratesEveryBodyShape() throws {
        // Status calls accept missing, null, object, and scalar `data` across
        // versions. Only success/error decide.
        for body in ["", "\"data\":42,", "\"data\":null,", "\"data\":{\"x\":1},"] {
            let raw = "{\"success\":true,\(body)\"error\":\"\"}"
            let envelope = try EngineTransport.envelope(of: raw, as: XrayJSONValue?.self)
            XCTAssertNoThrow(try EngineTransport.resolvedStatus(envelope: envelope))
        }
        let failed = try EngineTransport.envelope(
            of: "{\"success\":false,\"error\":\"boom\"}", as: XrayJSONValue?.self)
        XCTAssertThrowsError(try EngineTransport.resolvedStatus(envelope: failed)) { error in
            guard case XrayError.engineFailed(let message) = error else {
                return XCTFail("expected .engineFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("boom"), "got: \(message)")
        }
    }

    func testNestingDepthGuardRejectsAttack() {
        // A thousand open brackets would exhaust the stack; the depth
        // pre-scan refuses first.
        let hostile = String(repeating: "[", count: 200)
        XCTAssertThrowsError(
            try EngineTransport.envelope(of: hostile, as: XrayJSONValue?.self)
        ) { error in
            guard case XrayError.bridgeFailed(let message) = error else {
                return XCTFail("expected .bridgeFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("nested"), "got: \(message)")
        }
    }

    // MARK: - Monitor host fail-fast

    func testMonitorFactoryRejectsHostPort() {
        XCTAssertThrowsError(try shared.trafficMonitor(port: 8080, host: "127.0.0.1:9090")) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("port"), "got: \(message)")
        }
    }

    // MARK: - Geo download error taxonomy

    func testGeoDownload404IsBridgeFailure() async throws {
        HTTPStub.replies = [
            HTTPStub.stubIP: HTTPStub.Reply(status: 200, body: Data([0x0A, 0x02, 0x00, 0x00])),
            HTTPStub.stubSite: HTTPStub.Reply(status: 404, body: Data()),
        ]
        let downloader = XrayGeoDownloader(geoIPURL: HTTPStub.stubIP, geoSiteURL: HTTPStub.stubSite)
        downloader.urlSession = HTTPStub.session()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreXrayGeoTaxonomyTests")
            .appendingPathComponent(UUID().uuidString)
        do {
            try await downloader.download(into: dir)
            XCTFail("expected a download error")
        } catch {
            // Server failure is a bridge failure naming URL and status.
            guard case XrayError.bridgeFailed(let message) = error else {
                return XCTFail("expected .bridgeFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("404"), "got: \(message)")
        }
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Config+options launch overloads

    func testStartConfigWithOptionsAndDeadline() async throws {
        let config = try shared.configuration(.json(minimalJSON))
        let session = shared.newSession()
        try await session.start(config, options: shared.options(), deadline: 30)
        XCTAssertTrue(try session.isRunning())
        try session.stop()
    }

    func testProxyConfigurationDiagnosticsReceivesBuildNotes() throws {
        var lines: [String] = []
        let link = "vless://12345678-abcd-abcd-abcd-123456789abc@example.com:443?type=tcp&security=tls&encryption=none&sni=example.com#Node"
        let config = try shared.proxyConfiguration(
            .shareLinks(link), socksPort: 18080, httpPort: 18081,
            diagnostics: { lines.append($0) })
        // Diagnostics flow into the throwaway session logger, reaching the
        // caller sink.
        XCTAssertFalse(config.json.isEmpty)
        XCTAssertTrue(lines.contains { $0.contains("assembled configuration") }, "got: \(lines)")
    }

    func testProxyConfigurationDropsDNSRelayOnRequest() throws {
        let link = "vless://12345678-abcd-abcd-abcd-123456789abc@example.com:443?type=tcp&security=tls&encryption=none&sni=example.com#Node"
        let dropped = try shared.proxyConfiguration(.shareLinks(link), dnsRelay: false)
        let droppedObject = try decoded(dropped.json)
        let droppedTags = droppedObject["inbounds"]?.arrayValue?.compactMap { $0["tag"]?.stringValue } ?? []
        XCTAssertFalse(droppedTags.contains("dns-in"), "dnsRelay: false must drop the relay, got: \(droppedTags)")
        let kept = try shared.proxyConfiguration(.shareLinks(link))
        let keptObject = try decoded(kept.json)
        let keptTags = keptObject["inbounds"]?.arrayValue?.compactMap { $0["tag"]?.stringValue } ?? []
        XCTAssertTrue(keptTags.contains("dns-in"), "the relay ships by default, got: \(keptTags)")
    }

    // MARK: - Audit R1: re-applying options is idempotent

    func testBuildIsIdempotentOverAllOptionKinds() throws {
        let tun = try shared.tun(fileDescriptor: 7)
        let options = shared.options(
            sniffing: shared.sniffing(),
            routing: shared.routing(final: .direct),
            credentials: shared.credentials(username: "u", password: "p"),
            tun: tun,
            environment: ["xray.location.asset": "/tmp"],
            geoCheck: false,
            dns: shared.dns(hosts: ["example.com": "1.2.3.4"]),
            log: shared.log(level: .warning),
            metricsPort: 18081
        )
        let session = shared.newSession()
        let first = try session.build(.json(minimalJSON), options: options)
        let second = try session.build(.json(first.json), options: options)
        XCTAssertEqual(first.json, second.json, "re-applying the same options must not change the document")
        let object = try decoded(second.json)
        let tuns = object["inbounds"]?.arrayValue?.filter { $0["protocol"] == .string("tun") } ?? []
        XCTAssertEqual(tuns.count, 1, "exactly one TUN inbound after two builds")
    }

    // MARK: - Audit R2: assembly credentials guard the assembly's own entry

    func testAssemblyCredentialsGuardOwnSocksEntry() throws {
        let outbound = #"{"protocol":"freedom","tag":"proxy"}"#
        var assembly = shared.assembler(.outboundJson(outbound))
        assembly.socks = try shared.socksEntry(port: 10808)
        assembly.credentials = shared.credentials(username: "u", password: "p")
        let config = try assembly.assemble()
        let socks = try decoded(config.json)["inbounds"]?.arrayValue?.first {
            $0["protocol"] == .string("socks")
        }
        XCTAssertEqual(socks?["settings"]?["auth"], .string("password"))
        XCTAssertEqual(socks?["settings"]?["users"]?.arrayValue?.first?["user"], .string("u"))
    }

    func testProxyConfigurationWithCredentialsSucceeds() throws {
        let outbound = #"{"protocol":"freedom","tag":"proxy"}"#
        let config = try shared.proxyConfiguration(
            .outboundJson(outbound),
            credentials: shared.credentials(username: "u", password: "p")
        )
        let socks = try decoded(config.json)["inbounds"]?.arrayValue?.first {
            $0["protocol"] == .string("socks")
        }
        XCTAssertEqual(socks?["settings"]?["auth"], .string("password"))
    }

    // MARK: - Audit R8: overall subscription budget and redaction

    func testSlowDripFeedTimesOutWithinBudget() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DripFeedStub.self]
        let session = shared.newSession()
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
        let session = shared.newSession()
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

    // MARK: - Audit R11: JSON feeds launch as documents

    func testJSONFeedLaunchesAsDocument() async throws {
        let doc = #"{"log":{"loglevel":"warning"},"inbounds":[],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        HTTPStub.replies[HTTPStub.stubFeed] = HTTPStub.Reply(status: 200, body: Data(doc.utf8))
        defer { HTTPStub.replies[HTTPStub.stubFeed] = nil }
        let session = shared.newSession()
        session.urlSession = HTTPStub.session()
        session.launchOverride = { _ in }
        defer { session.launchOverride = nil }
        try await session.start(
            remoteSubscription: HTTPStub.stubFeed, deadline: 10, timeoutSeconds: 5
        )
        XCTAssertNotNil(session.connectedSince)
        try session.stop()
    }

    // MARK: - Audit R2 (review round 2): feed sanitization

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
        let session = shared.newSession()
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

    // MARK: - Audit R5 (review round 2): tun-fd backstop on every path

    private var tunDocWithoutEnv: String {
        #"{"log":{"loglevel":"warning"},"inbounds":[{"tag":"tunIn","protocol":"tun","listen":"127.0.0.1","settings":{"mtu":1500}}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
    }

    func testRawTunDocumentWithoutEnvGainsEmptyFD() throws {
        let session = shared.newSession()
        let prepared = session.prepareDirectJSON(tunDocWithoutEnv)
        let env = try decoded(prepared).objectValue?["env"]?.objectValue
        XCTAssertEqual(env?["xray.tun.fd"], .string(""))
    }

    func testRawTunDocumentWithDescriptorLaunchesUntouched() throws {
        let doc = #"{"log":{"loglevel":"warning"},"env":{"xray.tun.fd":"7"},"inbounds":[{"tag":"tunIn","protocol":"tun","listen":"127.0.0.1","settings":{"mtu":1500}}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        let session = shared.newSession()
        XCTAssertEqual(
            session.prepareDirectJSON(doc), doc,
            "a named descriptor must pass through byte-identical"
        )
        XCTAssertEqual(
            session.prepareDirectJSON(minimalJSON), minimalJSON,
            "a document without tun must pass through byte-identical"
        )
    }

    func testBuildHandTunWithoutOptionsGainsEmptyFD() throws {
        let config = try shared.newSession().build(.json(tunDocWithoutEnv))
        let env = try decoded(config.json).objectValue?["env"]?.objectValue
        XCTAssertEqual(env?["xray.tun.fd"], .string(""))
    }

    func testUppercaseOnlyFDNotShadowedByBuild() throws {
        let doc = #"{"log":{"loglevel":"warning"},"env":{"XRAY_TUN_FD":"7"},"inbounds":[{"tag":"tunIn","protocol":"tun","listen":"127.0.0.1","settings":{"mtu":1500}}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        let config = try shared.newSession().build(.json(doc))
        let env = try decoded(config.json).objectValue?["env"]?.objectValue
        XCTAssertNil(
            env?["xray.tun.fd"],
            "an uppercase-only descriptor must not gain an empty canonical key that shadows it"
        )
        XCTAssertEqual(env?["XRAY_TUN_FD"], .string("7"))
    }

    func testPrepareDirectJSONPreservesUppercaseFD() throws {
        let doc = #"{"log":{"loglevel":"warning"},"env":{"XRAY_TUN_FD":"7"},"inbounds":[{"tag":"tunIn","protocol":"tun","listen":"127.0.0.1","settings":{"mtu":1500}}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        XCTAssertEqual(
            shared.newSession().prepareDirectJSON(doc), doc,
            "an uppercase-only descriptor must pass through byte-identical"
        )
    }

    func testPreflightAcceptsUppercaseFD() throws {
        let doc = #"{"log":{"loglevel":"warning"},"env":{"XRAY_TUN_FD":"7"},"inbounds":[{"tag":"tunIn","protocol":"tun","listen":"127.0.0.1","settings":{"mtu":1500}}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        let problems = try shared.newSession().preflightIssues(.json(doc))
        XCTAssertTrue(problems.isEmpty, "unexpected problems: \(problems)")
    }

    // MARK: - Audit R6 (review round 2): validate leaves process env alone

    func testValidateDoesNotApplyDocumentEnv() throws {
        let marker = "/tmp/validate-probe-\(UUID().uuidString)"
        let old = getenv("xray.location.asset").map { String(cString: $0) }
        unsetenv("xray.location.asset")
        defer {
            if let old { setenv("xray.location.asset", old, 1) }
            else { unsetenv("xray.location.asset") }
        }
        let doc = #"{"log":{"loglevel":"warning"},"env":{"xray.location.asset":"\#(marker)"},"inbounds":[],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        try XrayConfig(json: doc).validate()
        XCTAssertNil(
            getenv("xray.location.asset"),
            "validate must not apply the document env to the process"
        )
    }
    // MARK: - Audit R11: offline section list parity with the engine

    func testOfflineSectionListMatchesEngine() throws {
        // Every known section must survive the engine check; shapes mirror
        // factory output. Unknown keys are ignored on both sides; `reverse`
        // is rejected by both.
        let doc = """
        {"log":{"loglevel":"warning"},\
        "metrics":{"tag":"m","listen":"127.0.0.1:18081"},"stats":{},\
        "observatory":{"subjectSelector":["proxy"],"probeURL":"https://www.google.com/generate_204","probeInterval":"1m"},\
        "burstObservatory":{"pingConfig":{"destination":"https://www.google.com/generate_204","interval":"1m","timeout":"30s"},"subjectSelector":["proxy"]},\
        "dns":{},"fakedns":[{"ipPool":"198.18.0.0/16","poolSize":512}],"fakeDns":[{"ipPool":"198.18.0.0/16","poolSize":512}],\
        "inbounds":[],"outbounds":[{"tag":"proxy","protocol":"freedom"}],\
        "routing":{"rules":[]},"policy":{"system":{"statsInboundUplink":true}},\
        "transport":{},"api":{"tag":"api"},"script":{},"env":{},"remarks":"parity",\
        "version":{},"geodata":{}}
        """
        try XrayConfig(json: doc).validate()
    }

    func testOfflineRejectsReverseSection() throws {
        // Unknown-key tolerance excepts `reverse`: the engine rejects the
        // removed legacy portal instead of ignoring it.
        XCTAssertThrowsError(try XrayConfig(json: #"{"reverse":{}}"#).validateOffline()) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("reverse"), "got: \(message)")
        }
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
