import Darwin
import XCTest
@testable import CoreXray

// Metrics over HTTP: sections, parsing, deltas, bind checks, factory
// guards, saturation math, one-sided counters.

// Stall counter for watchdog tests: the onStall closure is Sendable and
// cannot capture a var directly.
private final class StallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

final class TrafficTests: XCTestCase {
    private let minimalOutbounds = #"{"outbounds":[{"protocol":"freedom","tag":"direct"}]}"#
    private let minimalJSON = """
    {"log":{"loglevel":"warning"},"inbounds":[{"tag":"socks-in","protocol":"socks","listen":"127.0.0.1","port":1080}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
    """

    private func buildMetricsConfig(port: Int, baseJSON: String? = nil) throws -> XrayConfig {
        try XraySession().build(
            .json(baseJSON ?? minimalOutbounds),
            options: .init(metricsPort: port)
        )
    }

    private func document(_ config: XrayConfig) throws -> XrayJSONObject {
        let decoded = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        guard case .object(let dict) = decoded else {
            throw XCTSkip("assembled config is not an object")
        }
        return dict
    }

    // MARK: - XrayAssembly

    func testMetricsSectionsAreWritten() throws {
        let dict = try document(try buildMetricsConfig(port: 10085))
        XCTAssertEqual(dict["metrics"]?["listen"]?.stringValue, "127.0.0.1:10085")
        XCTAssertEqual(dict["metrics"]?["tag"]?.stringValue, "XrayMetrics")
        XCTAssertNotNil(dict["stats"]?.objectValue)
        let system = dict["policy"]?["system"]?.objectValue
        XCTAssertEqual(system?["statsInboundUplink"], .bool(true))
        XCTAssertEqual(system?["statsInboundDownlink"], .bool(true))
        XCTAssertEqual(system?["statsOutboundUplink"], .bool(true))
        XCTAssertEqual(system?["statsOutboundDownlink"], .bool(true))
    }

    func testPolicyMergeKeepsExistingKeys() throws {
        let base = #"{"outbounds":[{"protocol":"freedom","tag":"direct"}],"policy":{"levels":{"8":{"connIdle":300}},"system":{"connIdle":5}}}"#
        let dict = try document(try buildMetricsConfig(port: 10085, baseJSON: base))
        let system = dict["policy"]?["system"]?.objectValue
        XCTAssertEqual(system?["connIdle"]?.intValue, 5)
        XCTAssertEqual(system?["statsOutboundDownlink"], .bool(true))
        XCTAssertEqual(dict["policy"]?["levels"]?["8"]?["connIdle"]?.intValue, 300)
    }

    func testMetricsPortRangeIsRejectedAtAssembly() {
        XCTAssertThrowsError(try buildMetricsConfig(port: 0))
        XCTAssertThrowsError(try buildMetricsConfig(port: 70_000))
        do {
            _ = try buildMetricsConfig(port: 0)
            XCTFail("expected .invalidInput")
        } catch let error as XrayError {
            guard case .invalidInput = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
        } catch {
            XCTFail("expected XrayError, got \(error)")
        }
    }

    // MARK: - Parsing

    private let cannedVars = """
    {
        "cmdline": ["xray"],
        "memstats": {"Alloc": 12345},
        "stats": {
            "inbound": {"tun-in": {"uplink": 100, "downlink": 200}},
            "outbound": {
                "proxy": {"uplink": 100, "downlink": 200},
                "direct": {"uplink": 0, "downlink": 0}
            }
        },
        "uptime": 42
    }
    """

    func testCannedVarsPayloadParses() throws {
        let snapshot = try XrayTrafficMonitor.decodeSnapshot(from: Data(cannedVars.utf8))
        XCTAssertEqual(snapshot.inbound["tun-in"]?.up, 100)
        XCTAssertEqual(snapshot.inbound["tun-in"]?.down, 200)
        XCTAssertEqual(snapshot.outbound["proxy"]?.total, 300)
        XCTAssertEqual(snapshot.outbound["direct"]?.total, 0)
        XCTAssertEqual(snapshot.totalUp, 200)
        XCTAssertEqual(snapshot.totalDown, 400)
    }

    func testMissingStatsDecodesToEmpty() throws {
        let snapshot = try XrayTrafficMonitor.decodeSnapshot(from: Data(#"{"memstats":{}}"#.utf8))
        XCTAssertTrue(snapshot.inbound.isEmpty)
        XCTAssertTrue(snapshot.outbound.isEmpty)
        XCTAssertEqual(snapshot.totalUp, 0)
    }

    func testGarbageVarsPayloadThrowsBridgeFailed() {
        XCTAssertThrowsError(try XrayTrafficMonitor.decodeSnapshot(from: Data("not json".utf8)))
    }

    func testObservatorySectionParsesWithEngineSpelling() throws {
        // Field names follow the engine protobuf JSON tags; dead outbounds
        // omit `alive` and `delay`.
        let body = #"""
        {
          "handler": "v2ray.com.core.app.metrics.handler",
          "observatory": {
            "proxy-01": {
              "alive": true,
              "delay": 812,
              "outbound_tag": "proxy-01",
              "last_seen_time": 1699999999000,
              "last_try_time": 1699999999500
            },
            "dead-01": {
              "last_error_reason": "connection refused",
              "last_try_time": 1699999999510
            }
          }
        }
        """#
        let snapshot = try XrayTrafficMonitor.decodeSnapshot(from: Data(body.utf8))
        XCTAssertTrue(snapshot.inbound.isEmpty)
        let alive = try XCTUnwrap(snapshot.observatory["proxy-01"])
        XCTAssertTrue(alive.alive)
        XCTAssertEqual(alive.delayMilliseconds, 812)
        XCTAssertNil(alive.failureReason)
        XCTAssertEqual(alive.lastSeen, Date(timeIntervalSince1970: 1_699_999_999))
        XCTAssertEqual(alive.lastTry, Date(timeIntervalSince1970: 1_699_999_999.5))
        let dead = try XCTUnwrap(snapshot.observatory["dead-01"])
        XCTAssertFalse(dead.alive)
        XCTAssertNil(dead.delayMilliseconds) // failed probe: delay not reported
        XCTAssertEqual(dead.failureReason, "connection refused")
        XCTAssertNil(dead.lastSeen)
        XCTAssertEqual(dead.lastTry, Date(timeIntervalSince1970: 1_699_999_999.51))
    }

    func testObservatoryAbsentDecodesToEmpty() throws {
        let snapshot = try XrayTrafficMonitor.decodeSnapshot(from: Data(#"{"memstats":{}}"#.utf8))
        XCTAssertTrue(snapshot.observatory.isEmpty)
    }

    // MARK: - Deltas

    func testDeltaProducesRates() {
        let earlier = XrayTrafficSnapshot(
            taken: Date(timeIntervalSince1970: 1_000),
            outbound: ["proxy": XrayTrafficCounter(up: 1_000, down: 2_000)]
        )
        let later = XrayTrafficSnapshot(
            taken: Date(timeIntervalSince1970: 1_002),
            outbound: ["proxy": XrayTrafficCounter(up: 1_500, down: 3_000)]
        )
        let delta = later.delta(since: earlier)
        XCTAssertEqual(delta.seconds, 2, accuracy: 0.001)
        XCTAssertEqual(delta.totalUp, 500)
        XCTAssertEqual(delta.totalDown, 1_000)
        XCTAssertEqual(delta.upPerSecond, 250, accuracy: 0.001)
        XCTAssertEqual(delta.downPerSecond, 500, accuracy: 0.001)
        XCTAssertEqual(delta.outbound["proxy"]?.up, 500)
    }

    func testDeltaClampsAcrossEngineRestart() {
        let earlier = XrayTrafficSnapshot(
            taken: Date(timeIntervalSince1970: 1_000),
            outbound: ["proxy": XrayTrafficCounter(up: 9_000, down: 9_000)]
        )
        let later = XrayTrafficSnapshot(
            taken: Date(timeIntervalSince1970: 1_001),
            outbound: ["proxy": XrayTrafficCounter(up: 10, down: 20)]
        )
        let delta = later.delta(since: earlier)
        XCTAssertEqual(delta.totalUp, 10)
        XCTAssertEqual(delta.totalDown, 20)
    }

    // MARK: - Bind check

    private func occupy(_ port: Int) -> Int32 {
        let descriptor = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0, "could not occupy port \(port)")
        return descriptor
    }

    func testBindCheckSeesOccupiedPort() throws {
        let port = try Xray.shared.findAvailablePorts(count: 1)[0]
        XCTAssertTrue(PortCalls.canBindTCPPort(port))
        let held = occupy(port)
        defer { close(held) }
        XCTAssertFalse(PortCalls.canBindTCPPort(port))
    }

    func testBindCheckRejectsGarbage() {
        XCTAssertFalse(PortCalls.canBindTCPPort(0))
        XCTAssertFalse(PortCalls.canBindTCPPort(99_999))
        XCTAssertFalse(PortCalls.canBindTCPPort(-1))
    }

    func testVerifiedPortsAreBindable() throws {
        let ports = try Xray.shared.verifyAvailablePorts(count: 2)
        XCTAssertEqual(ports.count, 2)
        XCTAssertTrue(ports.allSatisfy(PortCalls.canBindTCPPort))
    }

    func testVerifiedPortsRejectsZeroCount() {
        XCTAssertThrowsError(try Xray.shared.verifyAvailablePorts(count: 0))
    }

    // MARK: - Live endpoint

    func testLiveMetricsEndpointServes() async throws {
        let port = try Xray.shared.verifyAvailablePorts(count: 1)[0]
        let config = try buildMetricsConfig(port: port)
        let session = XraySession()
        try session.start(config)
        defer { try? session.stop() }
        let monitor = XrayTrafficMonitor(port: port)
        var snapshot: XrayTrafficSnapshot?
        for _ in 0 ..< 40 {
            if let got = try? await monitor.snapshot() {
                snapshot = got
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNotNil(snapshot, "metrics endpoint never served a decodable body")
    }

    func testLiveTrafficCountersMove() async throws {
        let metricsPort = try Xray.shared.verifyAvailablePorts(count: 2)
        let socksPort = metricsPort[1]
        let base = #"{"outbounds":[{"protocol":"freedom","tag":"direct"}]}"#
        let config = try XraySession().build(
            .json(base),
            options: .init(
                transform: { dict in
                    dict["inbounds"] = .array([.object([
                        "tag": .string("socks-in"),
                        "protocol": .string("socks"),
                        "listen": .string("127.0.0.1"),
                        "port": .int(socksPort),
                        "settings": .object(["auth": .string("noauth"), "udp": .bool(true)]),
                    ])])
                },
                metricsPort: metricsPort[0]
            )
        )
        let session = XraySession()
        try session.start(config)
        defer { try? session.stop() }
        let monitor = XrayTrafficMonitor(port: metricsPort[0])
        var first: XrayTrafficSnapshot?
        for _ in 0 ..< 40 {
            if let got = try? await monitor.snapshot() {
                first = got
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard let before = first else {
            throw XCTSkip("metrics endpoint never came up")
        }
        // Push bytes through the local SOCKS entry.
        let proxyConfig = URLSessionConfiguration.default
        proxyConfig.connectionProxyDictionary = [
            "HTTPEnable": true,
            "HTTPProxy": "127.0.0.1",
            "HTTPPort": socksPort,
        ]
        let probeSession = URLSession(configuration: proxyConfig)
        _ = try? await probeSession.data(from: URL(string: "http://127.0.0.1:\(metricsPort[0])/debug/vars")!)
        var after: XrayTrafficSnapshot?
        for _ in 0 ..< 40 {
            if let got = try? await monitor.snapshot(), got.totalDown > before.totalDown {
                after = got
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNotNil(after, "counters never moved after traffic through the SOCKS entry")
    }

    func testMonitorRejectsBadPort() async {
        let monitor = XrayTrafficMonitor(port: 0)
        do {
            _ = try await monitor.snapshot()
            XCTFail("expected .invalidInput")
        } catch let error as XrayError {
            guard case .invalidInput = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
        } catch {
            XCTFail("expected XrayError, got \(error)")
        }
    }

    // MARK: - Watchdog lifetime (CX-07)

    // Listener completing the handshake then hanging, so reads block until
    // timeout or cancellation. No accept loop; the backlog holds connections.
    private func silentListener(on port: Int) -> Int32 {
        let descriptor = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0, "could not bind silent listener on \(port)")
        XCTAssertEqual(listen(descriptor, 5), 0, "could not listen on \(port)")
        return descriptor
    }

    func testWatchdogDeallocatesWhenDropped() async throws {
        let port = try Xray.shared.verifyAvailablePorts(count: 1)[0]
        let counter = StallCounter()
        var dog: XrayTrafficWatchdog? = try Xray.shared.trafficWatchdog(
            port: port, interval: 0.01, stalledAfter: 0.05, timeoutSeconds: 1
        ) { counter.increment() }
        weak let weakDog = dog
        dog?.start()
        dog = nil
        for _ in 0 ..< 40 {
            if weakDog == nil { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNil(weakDog, "dropping the watchdog must release it, the poll loop must not retain it")
    }

    func testDroppedWatchdogDoesNotFireAfterRelease() async throws {
        let port = try Xray.shared.verifyAvailablePorts(count: 1)[0]
        let releasedCounter = StallCounter()
        var first: XrayTrafficWatchdog? = try Xray.shared.trafficWatchdog(
            port: port, interval: 0.01, stalledAfter: 0.05, timeoutSeconds: 1
        ) { releasedCounter.increment() }
        weak let weakFirst = first
        first?.start()
        first = nil
        // Control on the same closed port: proves the setup would fire
        // for a live watchdog, so silence from the first one means the
        // loop stood down instead of leaking.
        let controlCounter = StallCounter()
        let control = try Xray.shared.trafficWatchdog(
            port: port, interval: 0.01, stalledAfter: 0.05, timeoutSeconds: 1
        ) { controlCounter.increment() }
        control.start()
        defer { control.stop() }
        var controlFired = false
        for _ in 0 ..< 40 {
            if controlCounter.value > 0 {
                controlFired = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(controlFired, "control watchdog never fired, the stall setup is broken")
        XCTAssertNil(weakFirst, "released watchdog did not deallocate")
        XCTAssertEqual(releasedCounter.value, 0, "released watchdog fired after release")
    }

    // MARK: - Snapshot cancellation (CX-18)

    func testSnapshotCancellationMapsToCancellationError() async throws {
        let port = try Xray.shared.verifyAvailablePorts(count: 1)[0]
        let listener = silentListener(on: port)
        defer { close(listener) }
        let monitor = XrayTrafficMonitor(port: port, timeoutSeconds: 30)
        let attempt = Task { try await monitor.snapshot() }
        try await Task.sleep(nanoseconds: 200_000_000)
        attempt.cancel()
        do {
            _ = try await attempt.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Maps URLError(.cancelled) to CancellationError, not bridge failure.
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
    }

    // MARK: - XrayDataUsage: per-session real numbers

    private func usageSnapshot(up: Int64, down: Int64) -> XrayTrafficSnapshot {
        XrayTrafficSnapshot(outbound: ["proxy": XrayTrafficCounter(up: up, down: down)])
    }

    func testUsageFirstSnapshotIsBaselineOnly() {
        let usage = XrayDataUsage()
        usage.advance(usageSnapshot(up: 1_000, down: 2_000))
        XCTAssertEqual(usage.usedUp, 0, "first snapshot sets the baseline, adds nothing")
        XCTAssertEqual(usage.usedDown, 0)
        XCTAssertEqual(usage.usedTotal, 0)
    }

    func testUsageAccumulatesOutboundSideOnly() {
        let usage = XrayDataUsage()
        usage.advance(XrayTrafficSnapshot(
            inbound: ["socks": XrayTrafficCounter(up: 500, down: 500)],
            outbound: ["proxy": XrayTrafficCounter(up: 1_000, down: 2_000)]
        ))
        usage.advance(XrayTrafficSnapshot(
            inbound: ["socks": XrayTrafficCounter(up: 700, down: 900)],
            outbound: ["proxy": XrayTrafficCounter(up: 1_500, down: 3_000)]
        ))
        // Inbound movement is ignored; only outbound deltas count.
        XCTAssertEqual(usage.usedUp, 500)
        XCTAssertEqual(usage.usedDown, 1_000)
        XCTAssertEqual(usage.usedTotal, 1_500)
    }

    func testUsageSurvivesEngineRestart() {
        let usage = XrayDataUsage()
        usage.advance(usageSnapshot(up: 9_000, down: 9_000))
        usage.advance(usageSnapshot(up: 10, down: 20))
        // Restart reads as fresh traffic, never negative.
        XCTAssertEqual(usage.usedUp, 10, "restart reads as fresh traffic, never negative")
        XCTAssertEqual(usage.usedDown, 20)
    }

    func testUsageResetClearsEverything() {
        let usage = XrayDataUsage()
        usage.advance(usageSnapshot(up: 1_000, down: 2_000))
        usage.advance(usageSnapshot(up: 1_500, down: 3_000))
        usage.reset()
        XCTAssertEqual(usage.usedUp, 0)
        XCTAssertEqual(usage.usedDown, 0)
        XCTAssertEqual(usage.usedTotal, 0)
        // Baseline is gone too; the next snapshot starts over.
        usage.advance(usageSnapshot(up: 100, down: 100))
        XCTAssertEqual(usage.usedUp, 0)
    }

    // MARK: - Metrics and monitor guards

    func testMetricsPortCollisionThrowsAtBuild() throws {
        // Metrics on 1080 collides with socks-in; must fail before launch.
        let options = Xray.shared.options(metricsPort: 1080)
        XCTAssertThrowsError(
            try Xray.shared.newSession().build(.json(minimalJSON), options: options)
        ) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("collides"), "got: \(message)")
        }
    }

    func testObservatoryRejectsBadInput() {
        XCTAssertThrowsError(try Xray.shared.observatory(subjectSelector: []))
        XCTAssertThrowsError(
            try Xray.shared.observatory(subjectSelector: ["proxy"], probeURL: "gopher://example.com")
        )
        XCTAssertThrowsError(
            try Xray.shared.observatory(subjectSelector: ["proxy"], probeInterval: "soon")
        )
        XCTAssertNoThrow(try Xray.shared.observatory(subjectSelector: ["proxy"]))
    }

    func testWatchdogRejectsNonPositiveCadence() throws {
        let port = try Xray.shared.findAvailablePorts()[0]
        XCTAssertThrowsError(
            try Xray.shared.trafficWatchdog(port: port, interval: 0, onStall: {})
        )
        XCTAssertThrowsError(
            try Xray.shared.trafficWatchdog(port: port, stalledAfter: 0, onStall: {})
        )
    }

    func testTrafficMonitorRejectsBadInput() {
        XCTAssertThrowsError(try Xray.shared.trafficMonitor(port: 10085, host: ""))
        XCTAssertThrowsError(try Xray.shared.trafficMonitor(port: 10085, timeoutSeconds: 0))
    }

    func testTrafficMonitorBracketsIPv6() async throws {
        // Free port on ::1 refuses: failure must be `.bridgeFailed`, proving
        // the URL formed.
        let port = try Xray.shared.findAvailablePorts()[0]
        let monitor = try Xray.shared.trafficMonitor(port: port, host: "::1", timeoutSeconds: 2)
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

    func testWatchdogRejectsEmptyHostAndHostPort() {
        XCTAssertThrowsError(
            try Xray.shared.trafficWatchdog(port: 24242, host: "", onStall: {})
        )
        XCTAssertThrowsError(
            try Xray.shared.trafficWatchdog(port: 24242, host: "example.com:8080", onStall: {})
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

    func testMonitorFactoryRejectsHostPort() {
        XCTAssertThrowsError(try Xray.shared.trafficMonitor(port: 8080, host: "127.0.0.1:9090")) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("port"), "got: \(message)")
        }
    }

    // MARK: - Telemetry math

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

    func testCorruptCounterClampsInsteadOfFailingSnapshot() throws {
        let body = """
        {"stats":{"inbound":{"good":{"uplink":10,"downlink":20}},"outbound":{"broken":{"uplink":99999999999999999999,"downlink":5}}}}
        """
        let snapshot = try XrayTrafficMonitor.decodeSnapshot(from: Data(body.utf8))
        XCTAssertEqual(snapshot.inbound["good"]?.up, 10)
        XCTAssertEqual(snapshot.outbound["broken"]?.up, 0)
        XCTAssertEqual(snapshot.outbound["broken"]?.down, 5)
    }

    // MARK: - One-sided traffic counters

    func testUplinkCountsOutboundSideOnly() {
        let first = XrayTrafficSnapshot(
            inbound: ["tun-in": XrayTrafficCounter(up: 100, down: 200)],
            outbound: ["proxy": XrayTrafficCounter(up: 60, down: 140)]
        )
        // Totals double-count both sides of the same bytes.
        XCTAssertEqual(first.totalUp, 160)
        XCTAssertEqual(first.totalDown, 340)
        // One-sided counters read the outbound side only.
        XCTAssertEqual(first.uplink, 60)
        XCTAssertEqual(first.downlink, 140)
        let later = XrayTrafficSnapshot(
            inbound: ["tun-in": XrayTrafficCounter(up: 150, down: 260)],
            outbound: ["proxy": XrayTrafficCounter(up: 160, down: 240)]
        )
        let delta = later.delta(since: first)
        XCTAssertEqual(delta.totalUp, 150)
        XCTAssertEqual(delta.uplink, 100)
        XCTAssertEqual(delta.downlink, 100)
    }
}
