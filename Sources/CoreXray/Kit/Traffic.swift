import Foundation

// Live traffic via the engine XrayMetrics endpoint. Point assembly at a
// `metricsPort`, launch, then poll with `XrayTrafficMonitor`.

/// The engine XrayMetrics HTTP service: one object, one localhost listener.
/// Wired in by `metricsPort`.
///
/// ```swift
/// var assembly = Xray.shared.assembler(.shareLinks(text))
/// assembly.metricsPort = 10085
/// let config = try assembly.assemble()
/// ```
public struct XrayMetrics: Sendable {
    /// Section tag. Cosmetic; counters are keyed by inbound/outbound tag.
    public var tag: String
    /// Localhost port serving `/debug/vars`. Must not collide with entry ports.
    public var port: Int

    internal init(tag: String = "XrayMetrics", port: Int) {
        self.tag = tag
        self.port = port
    }

    var wireObject: XrayJSONObject {
        [
            "tag": .string(tag),
            "listen": .string("127.0.0.1:\(port)"),
        ]
    }
}

/// Byte counters for one tag, cumulative since engine start. Deltas across
/// a restart clamp instead of going negative.
public struct XrayTrafficCounter: Sendable {
    public var up: Int64
    public var down: Int64

    /// Read model: snapshots come from the engine; fakes build them by hand.
    public init(up: Int64 = 0, down: Int64 = 0) {
        self.up = up
        self.down = down
    }

    public var total: Int64 { up &+ down }

    /// Later minus earlier. A smaller later reading means the engine
    /// restarted; the whole later reading counts as new traffic.
    func delta(since earlier: XrayTrafficCounter) -> XrayTrafficCounter {
        XrayTrafficCounter(
            up: up >= earlier.up ? up - earlier.up : up,
            down: down >= earlier.down ? down - earlier.down : down
        )
    }
}

/// Per-outbound health probing as the `observatory` section. Results surface
/// as `XrayTrafficSnapshot.observatory`. Requires `metricsPort`.
/// The factory rejects an empty selector, a non-http(s) probe URL, and a
/// malformed Go interval. A selector matching nothing probes nothing and
/// reports nothing.
///
/// ```swift
/// Xray.shared.options(
///     metricsPort: 10085,
///     observatory: Xray.shared.observatory(subjectSelector: ["fast", "ua:icast"])
/// )
/// ```
public struct XrayObservatory: Sendable {
    /// Tag prefixes to probe. Plain prefix matching; the empty string
    /// matches every outbound, so scope selectors to proxy tags.
    public var subjectSelector: [String]

    /// Probe request URL. Fetched through every selected outbound on every
    /// interval; keep it light.
    public var probeURL: String

    /// Probe interval in Go duration syntax. Shorter intervals cost more
    /// data; `"0s"` disables probing at the engine.
    public var probeInterval: String

    /// Whether selected outbounds are probed at once instead of round-robin.
    public var enableConcurrency: Bool

    internal init(
        subjectSelector: [String],
        probeURL: String = "https://www.google.com/generate_204",
        probeInterval: String = "1m",
        enableConcurrency: Bool = false
    ) {
        self.subjectSelector = subjectSelector
        self.probeURL = probeURL
        self.probeInterval = probeInterval
        self.enableConcurrency = enableConcurrency
    }

    var wireObject: XrayJSONObject {
        [
            "subjectSelector": .array(subjectSelector.map(XrayJSONValue.string)),
            "probeURL": .string(probeURL),
            "probeInterval": .string(probeInterval),
            "enableConcurrency": .bool(enableConcurrency),
        ]
    }
}

/// One health probe result per selected outbound tag.
public struct XrayOutboundProbe: Sendable {
    /// Whether the outbound relayed the last probe.
    public var alive: Bool

    /// Round trip of the last successful probe, in milliseconds. Nil with
    /// no successful probe on record.
    public var delayMilliseconds: Int64?

    /// Engine text for the last probe failure. Nil when the last probe
    /// succeeded or none was made yet.
    public var failureReason: String?

    /// When the outbound was last known alive.
    public var lastSeen: Date?

    /// When the outbound was last tried, alive or not.
    public var lastTry: Date?

    /// Read model: probes come from the engine; fakes build them by hand.
    public init(alive: Bool, delayMilliseconds: Int64?, failureReason: String?, lastSeen: Date?, lastTry: Date?) {
        self.alive = alive
        self.delayMilliseconds = delayMilliseconds
        self.failureReason = failureReason
        self.lastSeen = lastSeen
        self.lastTry = lastTry
    }
}

/// One reading of the XrayMetrics endpoint.
public struct XrayTrafficSnapshot: Sendable {
    public var taken: Date
    public var inbound: [String: XrayTrafficCounter]
    public var outbound: [String: XrayTrafficCounter]
    /// Health probes, empty when no `observatory` section was assembled.
    public var observatory: [String: XrayOutboundProbe]

    /// Read model: snapshots come from the engine; fakes build them by hand.
    public init(
        taken: Date = Date(),
        inbound: [String: XrayTrafficCounter] = [:],
        outbound: [String: XrayTrafficCounter] = [:],
        observatory: [String: XrayOutboundProbe] = [:]
    ) {
        self.taken = taken
        self.inbound = inbound
        self.outbound = outbound
        self.observatory = observatory
    }

    /// Cumulative and saturating: sums clamp at `Int64.max` instead of
    /// wrapping.
    public var totalUp: Int64 {
        saturatingSum(inbound.values.map(\.up) + outbound.values.map(\.up))
    }

    public var totalDown: Int64 {
        saturatingSum(inbound.values.map(\.down) + outbound.values.map(\.down))
    }

    /// Outbound-side counts only. The engine counts every byte twice, so
    /// `totalUp` / `totalDown` are 2x the bytes on the wire.
    public var uplink: Int64 {
        saturatingSum(outbound.values.map(\.up))
    }

    /// Outbound-side downlink; see `uplink`.
    public var downlink: Int64 {
        saturatingSum(outbound.values.map(\.down))
    }

    /// Bytes moved between two snapshots, with rates from the wall-clock gap.
    public func delta(since earlier: XrayTrafficSnapshot) -> XrayTrafficDelta {
        let seconds = max(0, taken.timeIntervalSince(earlier.taken))
        func diffed(
            _ later: [String: XrayTrafficCounter],
            _ before: [String: XrayTrafficCounter]
        ) -> [String: XrayTrafficCounter] {
            // Union of both key sets: a tag dropped on restart still appears.
            var out: [String: XrayTrafficCounter] = [:]
            for tag in Set(later.keys).union(before.keys) {
                out[tag] = (later[tag] ?? XrayTrafficCounter()).delta(since: before[tag] ?? XrayTrafficCounter())
            }
            return out
        }
        let inboundDelta = diffed(inbound, earlier.inbound)
        let outboundDelta = diffed(outbound, earlier.outbound)
        let up = saturatingSum(inboundDelta.values.map(\.up) + outboundDelta.values.map(\.up))
        let down = saturatingSum(inboundDelta.values.map(\.down) + outboundDelta.values.map(\.down))
        return XrayTrafficDelta(
            seconds: seconds,
            inbound: inboundDelta,
            outbound: outboundDelta,
            totalUp: up,
            totalDown: down
        )
    }
}

/// Byte deltas for one interval, with totals and rates. `totalUp` /
/// `totalDown` double-count; `uplink` / `downlink` count outbound only.
public struct XrayTrafficDelta: Sendable {
    public var seconds: Double
    public var inbound: [String: XrayTrafficCounter]
    public var outbound: [String: XrayTrafficCounter]
    public var totalUp: Int64
    public var totalDown: Int64

    /// Read model: deltas come from diffing snapshots; fakes build them by hand.
    public init(
        seconds: Double = 0,
        inbound: [String: XrayTrafficCounter] = [:],
        outbound: [String: XrayTrafficCounter] = [:],
        totalUp: Int64 = 0,
        totalDown: Int64 = 0
    ) {
        self.seconds = seconds
        self.inbound = inbound
        self.outbound = outbound
        self.totalUp = totalUp
        self.totalDown = totalDown
    }

    /// Outbound-side bytes up over the interval.
    public var uplink: Int64 {
        saturatingSum(outbound.values.map(\.up))
    }

    /// Outbound-side bytes down over the interval.
    public var downlink: Int64 {
        saturatingSum(outbound.values.map(\.down))
    }

    public var upPerSecond: Double {
        seconds > 0 ? max(0, Double(totalUp) / seconds) : 0
    }

    public var downPerSecond: Double {
        seconds > 0 ? max(0, Double(totalDown) / seconds) : 0
    }

    /// Outbound-side upload speed.
    public var uplinkPerSecond: Double {
        seconds > 0 ? max(0, Double(uplink) / seconds) : 0
    }

    /// Outbound-side download speed.
    public var downlinkPerSecond: Double {
        seconds > 0 ? max(0, Double(downlink) / seconds) : 0
    }
}

/// Polls the XrayMetrics endpoint (`/debug/vars`) and returns typed
/// snapshots. Poll about once a second and diff consecutive snapshots
/// for speed:
///
/// ```swift
/// let monitor = try Xray.shared.trafficMonitor(port: 10085)
/// var previous = try await monitor.snapshot()
/// while session alive {
///     try await Task.sleep(nanoseconds: 1_000_000_000)
///     let now = try await monitor.snapshot()
///     let speed = now.delta(since: previous) // uplinkPerSecond / downlinkPerSecond
///     totals.up += speed.uplink
///     previous = now
/// }
/// ```
public struct XrayTrafficMonitor: Sendable {
    public var host: String
    public var port: Int
    /// Per request, so a wedged endpoint cannot hang the poll loop.
    public var timeoutSeconds: Double

    internal init(port: Int, host: String = "127.0.0.1", timeoutSeconds: Double = 5) {
        self.port = port
        self.host = host
        self.timeoutSeconds = timeoutSeconds
    }

    /// Rejects `host:port` shapes: the port belongs in `port`, not `host`.
    /// A bad host fails at construction, not on the first poll.
    static func checkHostShape(_ host: String) throws {
        let parts = host.split(separator: ":", omittingEmptySubsequences: false)
        if (host.hasPrefix("[") && host.contains("]:")) ||
            (!host.hasPrefix("[") && host.contains(":") && parts.count == 2 && parts.last?.allSatisfy(\.isNumber) == true) {
            throw XrayError.invalidInput("metrics host \(host) includes a port: pass the bare host and put the port in `port`")
        }
    }

    public func snapshot() async throws -> XrayTrafficSnapshot {
        guard (1 ... 65_535).contains(port) else {
            throw XrayError.invalidInput("metrics port \(port) is outside 1...65535")
        }
        // Stamp before the request: stamping after would drop request
        // latency from sub-second polls.
        let taken = Date()
        try Self.checkHostShape(host)
        // Bracket bare IPv6 literals so the port does not read as part of
        // the address.
        let hostPart = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        guard let url = URL(string: "http://\(hostPart):\(port)/debug/vars") else {
            throw XrayError.invalidInput("metrics host \(host) does not form a valid URL")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeoutSeconds
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            // Cancellation stays cancellable: URLSession reports it as
            // URLError(.cancelled), so map both instead of wrapping.
            if error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
                throw CancellationError()
            }
            throw XrayError.bridgeFailed("metrics request to \(host):\(port) failed: \(error.localizedDescription)")
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw XrayError.bridgeFailed("metrics endpoint returned HTTP \(code)")
        }
        return try Self.decodeSnapshot(from: data, taken: taken)
    }

    /// Parses one `/debug/vars` body. Public so fakes can build canned
    /// snapshots from canned JSON.
    public static func decodeSnapshot(from data: Data, taken: Date = Date()) throws -> XrayTrafficSnapshot {
        do {
            let payload = try JSONDecoder().decode(VarsPayload.self, from: data)
            return XrayTrafficSnapshot(
                taken: taken,
                inbound: payload.stats?.inbound?.mapValues { $0.counter } ?? [:],
                outbound: payload.stats?.outbound?.mapValues { $0.counter } ?? [:],
                observatory: payload.observatory?.compactMapValues { $0.probe } ?? [:]
            )
        } catch {
            throw XrayError.bridgeFailed("metrics response is not the expected JSON: \(error.localizedDescription)")
        }
    }
}

/// Fires `onStall` when traffic totals stop advancing for `stalledAfter`.
/// Polls `snapshot()` every `interval` and latches one fire per stall
/// episode, reset by any movement. An idle tunnel reads as stalled, so
/// start the watchdog after first traffic or set `stalledAfter`
/// generously. `onStall` runs on the watchdog task. Create, `start`,
/// and `stop` from one serial context.
public final class XrayTrafficWatchdog: @unchecked Sendable {
    private let monitor: XrayTrafficMonitor
    private let interval: TimeInterval
    private let stalledAfter: TimeInterval
    private let onStall: @Sendable () -> Void
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    /// Which `start` owns the current loop. Lets the loser stand down
    /// instead of double-polling and double-firing.
    private var epoch: Int = 0

    internal init(
        port: Int,
        host: String,
        interval: TimeInterval,
        stalledAfter: TimeInterval,
        timeoutSeconds: Double = 5,
        onStall: @escaping @Sendable () -> Void
    ) throws {
        guard (1 ... 65_535).contains(port) else {
            throw XrayError.invalidInput("metrics port \(port) is outside 1...65535")
        }
        guard interval >= 0.01 else {
            throw XrayError.invalidInput("traffic watchdog interval must be at least 10ms: sub-millisecond polling is socket churn that starves the poll loop it measures")
        }
        guard stalledAfter >= interval else {
            throw XrayError.invalidInput("traffic watchdog stalledAfter (\(stalledAfter)) must be at least the poll interval (\(interval)): anything shorter fires on the first late poll, not on a stall")
        }
        guard timeoutSeconds > 0 else {
            throw XrayError.invalidInput("traffic watchdog timeoutSeconds must be positive")
        }
        guard !host.isEmpty else {
            throw XrayError.invalidInput("traffic watchdog host must not be empty")
        }
        // Same shape rule as `snapshot()`: a `host:port` here would
        // otherwise fail every poll and read as a permanent stall.
        let parts = host.split(separator: ":", omittingEmptySubsequences: false)
        if (host.hasPrefix("[") && host.contains("]:")) ||
            (!host.hasPrefix("[") && host.contains(":") && parts.count == 2 && parts.last?.allSatisfy(\.isNumber) == true) {
            throw XrayError.invalidInput("traffic watchdog host \(host) includes a port: pass the bare host and put the port in `port`")
        }
        self.monitor = XrayTrafficMonitor(port: port, host: host, timeoutSeconds: timeoutSeconds)
        self.interval = interval
        self.stalledAfter = stalledAfter
        self.onStall = onStall
    }

    deinit {
        task?.cancel()
    }

    /// Begins polling. Restartable; the old loop exits at its next check.
    /// Polls can briefly overlap, so keep `onStall` idempotent.
    public func start() {
        lock.withLock {
            task?.cancel()
            epoch += 1
            let current = epoch
            // Copy the poll inputs out while self is strongly held. The
            // task below captures only these values plus a weak self, so
            // the loop never extends the watchdog's lifetime.
            let pollMonitor = monitor
            let pollInterval = interval
            let pollStalledAfter = stalledAfter
            let pollOnStall = onStall
            task = Task { [weak self] in
                await Self.run(
                    monitor: pollMonitor,
                    interval: pollInterval,
                    stalledAfter: pollStalledAfter,
                    onStall: pollOnStall,
                    shouldRun: { [weak self] in self?.isCurrent(current) ?? false }
                )
            }
        }
    }

    /// Stops polling. Safe when idle.
    public func stop() {
        lock.withLock {
            task?.cancel()
            task = nil
            epoch += 1
        }
    }

    /// Epoch check for one poll loop. False once stopped, restarted,
    /// or deallocated.
    private func isCurrent(_ candidate: Int) -> Bool {
        lock.withLock { candidate == epoch }
    }

    /// The poll loop. Static so the task owns no watchdog reference.
    private static func run(
        monitor: XrayTrafficMonitor,
        interval: TimeInterval,
        stalledAfter: TimeInterval,
        onStall: @Sendable () -> Void,
        shouldRun: @Sendable () -> Bool
    ) async {
        var last = try? await monitor.snapshot()
        var lastAdvance = ProcessInfo.processInfo.systemUptime
        var fired = false
        while !Task.isCancelled, shouldRun() {
            try? await Task.sleep(nanoseconds: trafficSleepNanoseconds(interval))
            guard !Task.isCancelled, shouldRun() else { return }
            // A failed snapshot counts as a stall. Start the watchdog after
            // one manual `snapshot()` or set `stalledAfter` generously.
            if let now = try? await monitor.snapshot() {
                if let previous = last {
                    // Any movement resets the clock. Only exactly-equal totals
                    // mean silence.
                    if now.uplink != previous.uplink || now.downlink != previous.downlink {
                        lastAdvance = ProcessInfo.processInfo.systemUptime
                        fired = false
                    }
                } else {
                    // Stall clock starts at first data, not at start.
                    lastAdvance = ProcessInfo.processInfo.systemUptime
                }
                last = now
            }
            if !fired, ProcessInfo.processInfo.systemUptime - lastAdvance >= stalledAfter {
                fired = true
                onStall()
            }
        }
    }
}

extension Xray {

    /// Starts a stall watchdog over the metrics endpoint on `port`. The
    /// port must be assembled in (see `metricsPort`).
    public func trafficWatchdog(
        port: Int,
        host: String = "127.0.0.1",
        interval: TimeInterval = 10,
        stalledAfter: TimeInterval = 60,
        timeoutSeconds: Double = 5,
        onStall: @escaping @Sendable () -> Void
    ) throws -> XrayTrafficWatchdog {
        try XrayTrafficWatchdog(port: port, host: host, interval: interval, stalledAfter: stalledAfter, timeoutSeconds: timeoutSeconds, onStall: onStall)
    }
}

// Saturating sum: clamps at `Int64.max` instead of wrapping.
private func saturatingSum(_ values: [Int64]) -> Int64 {
    values.reduce(0) { total, next in
        let (sum, overflow) = total.addingReportingOverflow(next)
        return overflow ? .max : sum
    }
}

// Seconds to nanoseconds for `Task.sleep(nanoseconds:)`. Clamped like the
// session copy.
private func trafficSleepNanoseconds(_ seconds: TimeInterval) -> UInt64 {
    UInt64(min(max(seconds, 0), 1e9) * 1_000_000_000)
}

// MARK: - Wire decoding (tolerant: the endpoint also serves Go runtime keys)

private struct VarsPayload: Decodable {
    var stats: VarsStats?
    /// Engine probe key, absent when no `observatory` section was assembled.
    var observatory: [String: VarsProbe]?
}

private struct VarsStats: Decodable {
    var inbound: [String: VarsCounter]?
    var outbound: [String: VarsCounter]?
}

private struct VarsCounter: Decodable {
    var uplink: Int64
    var downlink: Int64

    var counter: XrayTrafficCounter {
        XrayTrafficCounter(up: uplink, down: downlink)
    }

    enum CodingKeys: String, CodingKey {
        case uplink, downlink
    }

    init(from decoder: any Decoder) throws {
        // Clamp, never fail: one bad counter must not kill the snapshot.
        let container = try decoder.container(keyedBy: CodingKeys.self)
        uplink = (try? container.decodeIfPresent(Int64.self, forKey: .uplink)) ?? 0
        downlink = (try? container.decodeIfPresent(Int64.self, forKey: .downlink)) ?? 0
    }
}

/// Engine probe field spellings. Timestamps are milliseconds since epoch.
private struct VarsProbe: Decodable {
    var alive: Bool?
    var delay: Int64?
    var last_error_reason: String?
    var last_seen_time: Int64?
    var last_try_time: Int64?

    var probe: XrayOutboundProbe {
        XrayOutboundProbe(
            alive: alive ?? false,
            delayMilliseconds: normalizedDelay,
            failureReason: last_error_reason.flatMap { $0.isEmpty ? nil : $0 },
            lastSeen: last_seen_time.flatMap(Self.date),
            lastTry: last_try_time.flatMap(Self.date)
        )
    }

    /// A non-positive delay means no successful probe on record.
    private var normalizedDelay: Int64? {
        guard let delay, delay > 0 else { return nil }
        return delay
    }

    /// Engine timestamps are milliseconds since epoch. Non-positive means
    /// no data yet.
    private static func date(_ milliseconds: Int64) -> Date? {
        guard milliseconds > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
    }
}

/// Restart-proof data usage for one session. Counts outbound-side
/// `uplink`/`downlink` only. The first snapshot after `reset` sets the
/// baseline; an engine restart reads as fresh traffic. Thread-safe.
public final class XrayDataUsage: @unchecked Sendable {
    private let lock = NSLock()
    private var baseline: XrayTrafficSnapshot?
    private var up: Int64 = 0
    private var down: Int64 = 0

    public init() {}

    /// Adds one poll. Thread-safe.
    public func advance(_ snapshot: XrayTrafficSnapshot) {
        lock.withLock {
            if let previous = baseline {
                let d = snapshot.delta(since: previous)
                let (newUp, upOverflow) = up.addingReportingOverflow(d.uplink)
                up = upOverflow ? .max : newUp
                let (newDown, downOverflow) = down.addingReportingOverflow(d.downlink)
                down = downOverflow ? .max : newDown
            }
            baseline = snapshot
        }
    }

    /// Bytes uploaded this session (outbound side).
    public var usedUp: Int64 { lock.withLock { up } }
    /// Bytes downloaded this session (outbound side).
    public var usedDown: Int64 { lock.withLock { down } }
    /// `usedUp + usedDown`, saturating instead of trapping.
    public var usedTotal: Int64 {
        lock.withLock {
            let (sum, overflow) = up.addingReportingOverflow(down)
            return overflow ? .max : sum
        }
    }

    /// Clears the counters and the baseline.
    public func reset() {
        lock.withLock {
            baseline = nil
            up = 0
            down = 0
        }
    }
}
// Value factories for metrics, observatory, and the monitor.
extension Xray {
    /// Builds a metrics section by hand, for raw documents and transforms.
    /// The normal path is `options(metricsPort:)`.
    public func metrics(tag: String = "XrayMetrics", port: Int) throws -> XrayMetrics {
        try Self.validPort(port, name: "metrics")
        return XrayMetrics(tag: tag, port: port)
    }

    public func observatory(
        subjectSelector: [String],
        probeURL: String = "https://www.google.com/generate_204",
        probeInterval: String = "1m",
        enableConcurrency: Bool = false
    ) throws -> XrayObservatory {
        guard !subjectSelector.isEmpty else {
            throw XrayError.invalidInput("observatory needs at least one subjectSelector: an empty selector probes nothing")
        }
        guard let url = URL(string: probeURL), ["http", "https"].contains(url.scheme?.lowercased()) else {
            throw XrayError.invalidInput("observatory probeURL must be an http(s) URL, got \(probeURL)")
        }
        guard Self.isGoDuration(probeInterval) else {
            throw XrayError.invalidInput("observatory probeInterval must be a Go duration like \"30s\" or \"1m\", got \(probeInterval)")
        }
        return XrayObservatory(
            subjectSelector: subjectSelector, probeURL: probeURL,
            probeInterval: probeInterval, enableConcurrency: enableConcurrency
        )
    }

    /// Go duration syntax (`ParseDuration`).
    private static func isGoDuration(_ text: String) -> Bool {
        text.range(of: #"^[+-]?(\d+(\.\d+)?(ns|us|µs|ms|s|m|h))+$"#, options: .regularExpression) != nil
    }

    public func trafficMonitor(
        port: Int,
        host: String = "127.0.0.1",
        timeoutSeconds: Double = 5
    ) throws -> XrayTrafficMonitor {
        try Self.validPort(port, name: "traffic monitor")
        guard !host.isEmpty else {
            throw XrayError.invalidInput("traffic monitor host must not be empty")
        }
        try XrayTrafficMonitor.checkHostShape(host)
        guard timeoutSeconds > 0 else {
            throw XrayError.invalidInput("traffic monitor timeoutSeconds must be positive, got \(timeoutSeconds)")
        }
        return XrayTrafficMonitor(port: port, host: host, timeoutSeconds: timeoutSeconds)
    }
}
