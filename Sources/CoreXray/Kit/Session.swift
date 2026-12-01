import Foundation

// App-facing session: owns one launch lifecycle, assembles configurations
// from JSON or share links, and exposes inspect, transform, and log hooks.

/// Options for `build` and `start`. Defaults to proxy mode.
public struct XraySessionOptions {
    /// XraySniffing applied to inbounds without their own settings.
    public var sniffing: XraySniffing?

    /// Document patch applied after everything else.
    public var transform: ((inout XrayJSONObject) -> Void)?

    /// A complete routing section, written verbatim. Replaces any existing one.
    public var routing: XrayRouting?

    /// Username and password guarding local SOCKS inbounds. Other inbound
    /// types pass through unchanged.
    public var credentials: XrayCredentials?

    /// Device-wide capture through the engine TUN inbound. Replaces any
    /// same-tag `tun` inbound and merges `xray.tun.fd` into `env`.
    /// Nil means proxy mode.
    /// Launch where the interface lives: NetworkExtension on iOS, app on macOS.
    public var tun: XrayTunEntry?

    /// Extra env entries merged into `env` before the TUN descriptor.
    /// Existing document keys win.
    public var environment: [String: String]?

    /// Per-outbound health probing. Writes the `observatory` section and
    /// requires `metricsPort` to publish results. Each matching outbound is
    /// probed, so short intervals cost live traffic. Nil disables probing.
    public var observatory: XrayObservatory?

    /// Whether build verifies that `geosite:`/`geoip:` references resolve
    /// to files before launch. Plain domains and IPs never trigger it.
    /// Default true.
    public var geoCheck: Bool

    /// A dns section, written verbatim. Replaces any existing one.
    public var dns: XrayDNS?

    /// XrayFakeDNS pools, written verbatim as the `fakedns` array.
    /// Replaces any existing one.
    public var fakeDNS: [XrayFakeDNS]?

    /// A log section, written verbatim. Replaces any existing one.
    public var log: XrayLog?

    /// Metrics endpoint port. Adds a metrics listener on 127.0.0.1:port
    /// plus empty `stats` and system stat switches. Replaces any metrics
    /// section; existing policy keys are kept.
    public var metricsPort: Int?

    internal init(
        sniffing: XraySniffing? = nil,
        transform: ((inout XrayJSONObject) -> Void)? = nil,
        routing: XrayRouting? = nil,
        credentials: XrayCredentials? = nil,
        tun: XrayTunEntry? = nil,
        environment: [String: String]? = nil,
        observatory: XrayObservatory? = nil,
        geoCheck: Bool = true,
        dns: XrayDNS? = nil,
        fakeDNS: [XrayFakeDNS]? = nil,
        log: XrayLog? = nil,
        metricsPort: Int? = nil
    ) {
        self.sniffing = sniffing
        self.transform = transform
        self.routing = routing
        self.credentials = credentials
        self.tun = tun
        self.environment = environment
        self.observatory = observatory
        self.geoCheck = geoCheck
        self.dns = dns
        self.fakeDNS = fakeDNS
        self.log = log
        self.metricsPort = metricsPort
    }
}

/// Engine log file selected by `recentEngineLogs`.
public enum XrayEngineLogKind {
    case access
    case error
}

/// One launch lifecycle. Hold while the engine should live; stopping is
/// explicit through `stop()`. Confine each session to one serial context.
/// Only one instance runs per process: a new start replaces the old one,
/// and a superseded start stamps nothing. The `logger` runs uncaptured
/// and must be thread-safe.
///
/// ```swift
/// let session = Xray.shared.newSession { print("[xray]", $0) }
/// try session.start(.shareLinks(pastedText), options: Xray.shared.options(
///     sniffing: Xray.shared.sniffing(),
///     transform: { $0["log"] = ["loglevel": "warning"] }
/// ))
/// ```
public final class XraySession: @unchecked Sendable {
    // Mutable state behind `stateLock`; bridge calls are serialized by the
    // transport lane. Keep each session on one serial context.
    private let stateLock = NSLock()
    private var _logger: ((String) -> Void)?
    private var _entries: [String] = []
    private var _connectedSince: Date?
    private var _accessLogPath: String?
    private var _errorLogPath: String?
    /// Launch epoch: every start and stop bumps it, so a timed-out start
    /// never stops a newer launch.
    private var _generation: Int = 0
    /// Process-wide launch epoch shared by every session. A cleanup only
    /// fires when both epochs still match what it captured.
    private static let processLock = NSLock()
    private static var _processGeneration: Int = 0
    /// Shared timestamp formatter. Guarded by `stampLock` because
    /// `ISO8601DateFormatter` is not thread-safe.
    private static let stampLock = NSLock()
    private static let stamp = ISO8601DateFormatter()
    private static func stamped(_ message: String) -> String {
        let prefix = stampLock.withLock { stamp.string(from: Date()) }
        return "\(prefix) \(message)"
    }

    /// Transport for feed fetches. Set once before the first fetch;
    /// swapping it mid-fetch races the in-flight request.
    internal var urlSession: URLSession {
        get { stateLock.withLock { _urlSession } }
        set { stateLock.withLock { _urlSession = newValue } }
    }
    private var _urlSession: URLSession = .shared

    /// Test seam for the deadline start. Same set-once discipline as
    /// `urlSession`.
    internal var launchOverride: (@Sendable (String) throws -> Void)? {
        get { stateLock.withLock { _launchOverride } }
        set { stateLock.withLock { _launchOverride = newValue } }
    }
    private var _launchOverride: (@Sendable (String) throws -> Void)?

    /// Receives lifecycle notes. Every note is also kept in `recentLogs`.
    public var logger: ((String) -> Void)? {
        get { stateLock.withLock { _logger } }
        set { stateLock.withLock { _logger = newValue } }
    }

    /// When the running instance came up, if one did. Nil before the first
    /// start and after every stop.
    public var connectedSince: Date? {
        stateLock.withLock { _connectedSince }
    }

    /// Outbound-side upload/download totals, fed from a
    /// `XrayTrafficMonitor` poll loop via `advance`. Reset on every
    /// successful start, kept across `stop`. The reference is stable.
    ///
    /// ```swift
    /// let monitor = try engine.trafficMonitor(port: 10085)
    /// var previous = try await monitor.snapshot()
    /// while running {
    ///     try await Task.sleep(nanoseconds: 1_000_000_000)
    ///     let now = try await monitor.snapshot()
    ///     session.usage.advance(now)
    ///     label.text = "\(session.usage.usedDown) down / \(session.usage.usedUp) up"
    ///     previous = now
    /// }
    /// ```
    public let usage = XrayDataUsage()

    internal init(logger: ((String) -> Void)? = nil) {
        self._logger = logger
    }

    // MARK: - Launch options

    // MARK: - XrayAssembly (no launch)

    /// Assembles everything `start` would launch, applying `transform`
    /// last and the geo asset check after it. Use the result to inspect
    /// before launching.
    ///
    /// The transform works on a typed tree (`XrayJSONObject`).
    ///
    /// ```swift
    /// try session.build(.shareLinks(text), options: Xray.shared.options(
    ///     routing: Xray.shared.routing(
    ///         rules: [Xray.shared.routingRule(domains: ["googleadservices.com"],
    ///                                        destination: .proxy)],
    ///         final: .direct
    ///     )
    /// ))
    /// ```
    public func build(
        _ source: XrayConfigSource,
        options: XraySessionOptions? = nil
    ) throws -> XrayConfig {
        let options = options ?? XraySessionOptions()
        let json: String
        switch source {
        case .json(let text):
            json = text
        case .shareLinks(let links):
            json = try XrayConfig(shareLinks: links).json
        }
        let decoded: XrayJSONValue
        do {
            decoded = try JSONDecoder().decode(XrayJSONValue.self, from: Data(json.utf8))
        } catch {
            throw XrayError.invalidInput("configuration is not valid JSON")
        }
        guard case .object(var dict) = decoded else {
            throw XrayError.invalidInput("configuration is not a JSON object")
        }
        if let environment = options.environment {
            var env = dict["env"]?.objectValue ?? [:]
            for (key, value) in environment where env[key] == nil {
                env[key] = .string(value)
            }
            dict["env"] = .object(env)
        }
        if let tun = options.tun {
            var inbounds = dict["inbounds"]?.arrayValue ?? []
            let replacement = XrayJSONValue.object(tun.wireObject)
            // Re-applying the same options replaces the entry with the same tag.
            if let index = inbounds.firstIndex(where: {
                guard case .object(let entry) = $0 else { return false }
                return entry["tag"]?.stringValue == tun.tag
                    && entry["protocol"]?.stringValue == "tun"
            }) {
                inbounds[index] = replacement
            } else {
                inbounds.append(replacement)
            }
            dict["inbounds"] = .array(inbounds)
            tun.applyEnvironment(to: &dict)
        }
        if options.observatory != nil && options.metricsPort == nil {
            throw XrayError.invalidInput(
                "observatory is set but metricsPort is nil: probe answers are published on the metrics endpoint, so set metricsPort to read them"
            )
        }
        if let observatory = options.observatory {
            dict["observatory"] = .object(observatory.wireObject)
        }
        options.sniffing?.inject(into: &dict)
        if let dns = options.dns {
            dict["dns"] = .object(dns.wireObject)
        }
        if let fakeDNS = options.fakeDNS {
            dict["fakedns"] = .array(fakeDNS.map { .object($0.wireObject) })
        }
        if let log = options.log {
            dict["log"] = .object(log.wireObject)
        }
        if let metricsPort = options.metricsPort {
            guard (1 ... 65_535).contains(metricsPort) else {
                throw XrayError.invalidInput("metrics port \(metricsPort) is outside 1...65535")
            }
            dict["metrics"] = .object(XrayMetrics(port: metricsPort).wireObject)
            if dict["stats"] == nil {
                dict["stats"] = .object([:])
            }
            var policy = dict["policy"]?.objectValue ?? [:]
            var system = policy["system"]?.objectValue ?? [:]
            system["statsInboundUplink"] = .bool(true)
            system["statsInboundDownlink"] = .bool(true)
            system["statsOutboundUplink"] = .bool(true)
            system["statsOutboundDownlink"] = .bool(true)
            policy["system"] = .object(system)
            dict["policy"] = .object(policy)
        }
        if let routing = options.routing {
            if routing.rules.contains(where: { $0.destination == nil }) {
                throw XrayError.invalidInput("routing contains a rule with no destination: the engine requires every rule to name an outbound — a destination-less rule never matches, with or without traffic conditions")
            }
            if routing.rules.contains(where: { $0.isIneffective }) {
                throw XrayError.invalidInput("routing contains a rule that selects nothing: the engine rejects rules with no traffic fields — give it domains, ips, a port, a network, protocols, or inbound tags (a destination alone matches no traffic)")
            }
            for rule in routing.rules {
                for (field, value) in [("port", rule.port), ("network", rule.network)] {
                    if let value, value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        throw XrayError.invalidInput("routing rule has an empty \(field): the engine reads \"\" as a value, not as unset — drop the field or set it")
                    }
                }
                if rule.protocols.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                    throw XrayError.invalidInput("routing rule has an empty protocol entry: the engine matches it against nothing — drop it or set it")
                }
            }
            let proxyTag: String
            if routing.needsProxy {
                guard let resolved = Self.ensureProxyTag(in: &dict) else {
                    throw XrayError.invalidInput("routing sends traffic to the proxy but the document has no proxy outbound: point the rule at .direct, or add a proxy outbound")
                }
                proxyTag = resolved
            } else {
                proxyTag = Self.firstOutboundTag(in: dict) ?? "proxy"
            }
            dict["routing"] = .object(routing.wireObject(proxyTag: proxyTag))
            // Warns instead of throwing: the transform below can still add
            // the missing outbound.
            if case .object(let assembled) = dict["routing"],
               case .array(let rules) = assembled["rules"] {
                var defined: Set<String> = ["direct", "block", "dns-out"]
                if case .array(let outbounds) = dict["outbounds"] {
                    for outbound in outbounds {
                        if case .object(let entry) = outbound,
                           case .string(let tag) = entry["tag"] {
                            defined.insert(tag)
                        }
                    }
                }
                for rule in rules {
                    if case .object(let entry) = rule,
                       case .string(let tag) = entry["outboundTag"],
                       !defined.contains(tag) {
                        log("routing rule points at '\(tag)', which no outbound defines yet: a transform may add it, or it may be a typo that fails at traffic time")
                    }
                }
            }
            // A match-all above `final` claims every connection, so `final`
            // never fires. Flag it.
            let matchAll = routing.rules.filter { $0.isMatchAll }
            if routing.final != nil && !matchAll.isEmpty {
                log("routing has \(matchAll.count) match-all rule(s) above `final`: they claim every connection, so the final never fires — move them below or narrow them")
            }
        }
        options.transform?(&dict)
        // Credentials run after the transform, so transform-added SOCKS
        // inbounds are guarded too.
        try Self.applyCredentials(options.credentials, to: &dict)
        // Relay route and standard outbounds run after the transform for
        // the same reason. Explicit routes win.
        Self.ensureDNSRelayRoute(in: &dict)
        Self.ensureStandardOutbounds(in: &dict)
        // Re-derived after the transform, which can add `observatory` or
        // delete `metrics`.
        if dict["observatory"] != nil && dict["metrics"] == nil {
            throw XrayError.invalidInput(
                "observatory is set but the document has no metrics section: probe answers are published on the metrics endpoint, so set metricsPort to read them"
            )
        }
        if let metricsPort = options.metricsPort {
            var taken: [Int] = []
            if case .array(let inbounds) = dict["inbounds"] {
                for inbound in inbounds {
                    guard case .object(let entry) = inbound else { continue }
                    if case .int(let port) = entry["port"] {
                        taken.append(port)
                    } else if case .string(let text) = entry["port"], let port = Int(text) {
                        taken.append(port)
                    }
                }
            }
            if taken.contains(metricsPort) {
                throw XrayError.invalidInput("metrics port \(metricsPort) collides with an inbound listening on the same port: pick a dedicated port")
            }
        }
        if options.geoCheck {
            try Self.checkGeoAssets(in: dict)
        }
        // Backstop for tun documents from source text or the transform:
        // name an explicitly empty `xray.tun.fd`.
        XrayTunEntry.ensureEnvFD(in: &dict)
        let text = try EngineTransport.serialize(.object(dict))
        log("assembled configuration (\(text.utf8.count) bytes)")
        return XrayConfig(json: text)
    }

    // MARK: - Launch

    /// Builds from `source` with `options` and launches the engine with
    /// the result. Blocks until the engine is up.
    public func start(
        _ source: XrayConfigSource,
        options: XraySessionOptions? = nil
    ) throws {
        try start(try build(source, options: options))
    }

    /// Launches an assembled configuration. Blocks until up; prefer a
    /// background task from UI code. Replaces a running instance first.
    /// Log paths are adopted only on success.
    public func start(_ config: XrayConfig) throws {
        let json = prepareDirectJSON(config.json)
        try replaceRunningInstance()
        let generation = nextGeneration()
        let process = Self.currentProcessGeneration()
        let dict = documentDict(from: json)
        if let dict { clearStaleTunDescriptorIfNeeded(for: dict) }
        log("launching engine (\(json.utf8.count) bytes of configuration)")
        try LifecycleCalls.launch(json)
        if generation == currentGeneration() && process == Self.currentProcessGeneration() {
            if let dict { recordLogPaths(from: dict) }
            markLaunched()
            log("engine launched")
        } else {
            // Superseded mid-launch by a newer start: the engine may be
            // up, but the stamps belong to the winner, not to us.
            log("engine launch superseded by a newer start; stamps skipped")
        }
    }

    /// Launches an assembled configuration with options. Same
    /// replace-first, adopt-on-success semantics as `start(_:)`.
    public func start(_ config: XrayConfig, options: XraySessionOptions? = nil) throws {
        try start(.json(config.json), options: options)
    }

    /// Launches JSON text as given: no conversion, sniffing, or transform.
    /// A `tun` inbound with no descriptor gets an explicitly empty
    /// `xray.tun.fd`. Log paths are adopted only on success.
    public func start(rawJSON json: String) throws {
        let prepared = prepareDirectJSON(json)
        try replaceRunningInstance()
        let generation = nextGeneration()
        let process = Self.currentProcessGeneration()
        let dict = documentDict(from: prepared)
        if let dict { clearStaleTunDescriptorIfNeeded(for: dict) }
        log("launching engine from raw JSON (\(prepared.utf8.count) bytes)")
        try LifecycleCalls.launch(prepared)
        if generation == currentGeneration() && process == Self.currentProcessGeneration() {
            if let dict { recordLogPaths(from: dict) }
            markLaunched()
            log("engine launched")
        } else {
            log("engine launch superseded by a newer start; stamps skipped")
        }
    }

    /// Reads a JSON file and launches it exactly as written.
    public func start(contentsOf url: URL) throws {
        let json: String
        do {
            json = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw XrayError.invalidInput("could not read config file at \(url.path): \(error.localizedDescription)")
        }
        try start(rawJSON: json)
    }

    /// Assembles with `options` and validates the result. Requires the
    /// engine stopped; while running, use `XrayConfig.validateOffline()`.
    public func validate(
        _ source: XrayConfigSource,
        options: XraySessionOptions? = nil
    ) throws {
        try build(source, options: options).validate()
    }

    /// Stops this process's running engine instance. Safe when idle. The
    /// stop invalidates any timed-out start still settling, so its cleanup
    /// stands down. Stop first, then confirm with `isRunning()`; no guard
    /// makes a stop wait for a launch still in flight. Blocks while queued
    /// behind lane work; from async code prefer `stopAsync()`.
    public func stop() throws {
        _ = nextGeneration()
        log("stopping engine")
        do {
            try LifecycleCalls.stop()
        } catch {
            // Engine state is uncertain: clear the stamp and rethrow, so the
            // caller knows the instance may still run.
            markStopped()
            log("engine stop failed: \(error)")
            throw error
        }
        markStopped()
        log("engine stopped")
    }

    /// Whether an engine instance started in this process is running.
    public func isRunning() throws -> Bool {
        return try LifecycleCalls.isRunning()
    }

    /// Bumps both epochs and returns the new session generation.
    private func nextGeneration() -> Int {
        let session = stateLock.withLock {
            _generation += 1
            return _generation
        }
        _ = Self.claimProcessGeneration()
        return session
    }

    /// Current session epoch for guarding post-launch stamps.
    private func currentGeneration() -> Int {
        stateLock.withLock { _generation }
    }

    /// Bumps the process-wide epoch and returns the new value. Lock order
    /// is always stateLock before processLock, never the reverse.
    private static func claimProcessGeneration() -> Int {
        processLock.withLock {
            _processGeneration += 1
            return _processGeneration
        }
    }

    private static func currentProcessGeneration() -> Int {
        processLock.withLock { _processGeneration }
    }

    /// Decodes launch JSON for post-launch adoption. Nil means skip
    /// adoption, never throw. Accepts `//` and `/* */` comments like the
    /// engine loader does.
    private func documentDict(from json: String) -> XrayJSONObject? {
        Self.tolerantDict(from: json)
    }

    /// Applies the tun-fd backstop to a direct launch document. Returns
    /// the input byte-identical unless a `tun` inbound lacks a descriptor.
    internal func prepareDirectJSON(_ json: String) -> String {
        guard let dict = Self.tolerantDict(from: json),
              XrayTunEntry.missingEnvFD(in: dict) else { return json }
        var fixed = dict
        XrayTunEntry.ensureEnvFD(in: &fixed)
        return (try? EngineTransport.serialize(.object(fixed))) ?? json
    }

    /// Strict decode first, comment-stripped fallback second.
    internal static func tolerantDict(from json: String) -> XrayJSONObject? {
        let data = Data(json.utf8)
        if let decoded = try? JSONDecoder().decode(XrayJSONValue.self, from: data),
           case .object(let dict) = decoded { return dict }
        guard let stripped = Self.strippingJSONComments(json),
              let decoded = try? JSONDecoder().decode(XrayJSONValue.self, from: Data(stripped.utf8)),
              case .object(let dict) = decoded else { return nil }
        return dict
    }

    /// Removes `//` and `/* */` comments outside string literals.
    /// Returns nil when quotes never close.
    private static func strippingJSONComments(_ json: String) -> String? {
        var out = ""
        out.reserveCapacity(json.count)
        var index = json.startIndex
        var inString = false
        while index < json.endIndex {
            let char = json[index]
            if inString {
                out.append(char)
                if char == "\\" {
                    let next = json.index(after: index)
                    if next < json.endIndex {
                        out.append(json[next])
                        index = json.index(after: next)
                        continue
                    }
                } else if char == "\"" {
                    inString = false
                }
                index = json.index(after: index)
                continue
            }
            if char == "\"" {
                inString = true
                out.append(char)
                index = json.index(after: index)
                continue
            }
            let next = json.index(after: index)
            if char == "/" && next < json.endIndex {
                if json[next] == "/" {
                    while index < json.endIndex && json[index] != "\n" {
                        index = json.index(after: index)
                    }
                    continue
                }
                if json[next] == "*" {
                    var cursor = json.index(after: next)
                    var closed = false
                    while cursor < json.endIndex {
                        if json[cursor] == "*" {
                            let after = json.index(after: cursor)
                            if after < json.endIndex && json[after] == "/" {
                                cursor = json.index(after: after)
                                closed = true
                                break
                            }
                        }
                        cursor = json.index(after: cursor)
                    }
                    guard closed else { return nil }
                    index = cursor
                    continue
                }
            }
            out.append(char)
            index = json.index(after: index)
        }
        guard !inString else { return nil }
        return out
    }

    /// Asset directory named in a JSON feed's own `env`, if any. Applies
    /// only when neither caller options nor an explicit directory named one.
    internal static func feedEnvAsset(in feed: XrayJSONObject?) -> String? {
        guard case .object(let env) = feed?["env"] else { return nil }
        if let dir = env["xray.location.asset"]?.stringValue, !dir.isEmpty { return dir }
        if let dir = env["XRAY_LOCATION_ASSET"]?.stringValue, !dir.isEmpty { return dir }
        return nil
    }

    /// Host plus path without query or fragment for error text. Subscription
    /// URLs can carry tokens, and error text lands in logs and reports.
    internal static func redactedURL(_ url: URL) -> String {
        let shown = (url.host ?? "") + url.path
        return shown.isEmpty ? "subscription" : shown
    }

    /// Clears a stale TUN descriptor from the process before launching a
    /// document with a TUN inbound but no descriptor of its own. Runs at
    /// launch, never at build.
    private func clearStaleTunDescriptorIfNeeded(for dict: XrayJSONObject) {
        guard case .array(let inbounds) = dict["inbounds"],
              inbounds.contains(where: { $0.objectValue?["protocol"]?.stringValue == "tun" }) else { return }
        let env = dict["env"]?.objectValue ?? [:]
        // Empty strings and non-string values count as missing.
        let carriesFD = [env["xray.tun.fd"], env["XRAY_TUN_FD"]].contains {
            $0?.stringValue?.isEmpty == false
        }
        if !carriesFD {
            XrayTunEntry.clearStaleFileDescriptor()
        }
    }

    /// Clamped to zero at the low end; saturates instead of trapping.
    private static func nanoseconds(_ seconds: TimeInterval) -> UInt64 {
        UInt64(min(max(seconds, 0), 1e9) * 1_000_000_000)
    }

    /// Races an operation against a wall-clock budget. The timer throw is
    /// the budget error; the operation failure passes through untouched.
    /// The budget does not restart per byte.
    private static func withBudget<T>(
        seconds: TimeInterval,
        timeout: @autoclosure @escaping () -> Error,
        operation: @Sendable @escaping () async throws -> T
    ) async throws -> T {
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask(operation: operation)
            group.addTask {
                try await Task.sleep(nanoseconds: Self.nanoseconds(seconds))
                throw timeout()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw CancellationError()
            }
            return first
        }
    }

    /// First-wins latch for the deadline race. Lets exactly one side
    /// resume the shared continuation.
    private final class StartRaceGate: @unchecked Sendable {
        private let lock = NSLock()
        private var settled = false

        func settleOnce(_ action: () -> Void) {
            let first = lock.withLock {
                defer { settled = true }
                return !settled
            }
            if first { action() }
        }
    }

    /// Stops the instance left by a timed-out or cancelled start, but only
    /// when nothing newer began since. Best effort: errors are swallowed.
    private func stopIfCurrent(generation: Int, process: Int) {
        let proceed = stateLock.withLock { _generation == generation }
            && Self.processLock.withLock {
                guard Self._processGeneration == process else { return false }
                Self._processGeneration += 1
                return true
            }
        guard proceed else { return }
        try? stop()
    }

    /// Parks settle-first cleanup for a timed-out or cancelled deadline
    /// start: waits for the waiter to settle, then stops what it launched
    /// only when nothing newer began since.
    private func parkCompensatingStop(_ box: DeadlineRaceBox) {
        Task.detached { [weak self, box] in
            let waiter: Task<Void, Never>? = box.lock.withLock { box.waiter }
            _ = await waiter?.value
            let (generation, process, launched) = box.lock.withLock {
                (box.attemptGeneration, box.attemptProcess, box.didAttemptLaunch)
            }
            guard launched, let generation, let process else { return }
            if let self {
                self.stopIfCurrent(generation: generation, process: process)
            } else {
                Self.compensatedStop(process: process)
            }
        }
    }

    /// Every start replaces: stops a running instance first. Safe when idle.
    private func replaceRunningInstance() throws {
        let running: Bool
        do {
            running = try LifecycleCalls.isRunning()
        } catch {
            // Probe failed: clear the stamp and launch anyway. A live engine
            // answers the launch with a refusal the caller can act on.
            markStopped()
            log("engine state probe failed (\(error)); launching without knowing whether an instance runs")
            return
        }
        if running {
            try stop()
        }
    }

    /// Async variant of `replaceRunningInstance` with the same semantics.
    private func replaceRunningInstanceAsync() async throws {
        let running: Bool
        do {
            running = try await LifecycleCalls.isRunningAsync()
        } catch {
            markStopped()
            log("engine state probe failed (\(error)); launching without knowing whether an instance runs")
            return
        }
        if running {
            try await stopAsync()
        }
    }

    /// Async variant of `stop()`: suspends instead of blocking while the
    /// stop waits its turn on the lane. Same replace-first semantics and
    /// stamps. Prefer it from async contexts; like every bridge call it
    /// cannot be interrupted once the bridge itself wedges.
    public func stopAsync() async throws {
        _ = nextGeneration()
        log("stopping engine")
        do {
            try await LifecycleCalls.stopAsync()
        } catch {
            markStopped()
            log("engine stop failed: \(error)")
            throw error
        }
        markStopped()
        log("engine stopped")
    }

    // MARK: - Async conveniences

    /// Assembles on the caller, then replaces and launches without
    /// blocking. Starting again replaces a running instance first.
    public func start(
        _ source: XrayConfigSource,
        options: XraySessionOptions? = nil
    ) async throws {
        let config = try build(source, options: options)
        try await replaceRunningInstanceAsync()
        let generation = nextGeneration()
        let process = Self.currentProcessGeneration()
        let dict = documentDict(from: config.json)
        if let dict { clearStaleTunDescriptorIfNeeded(for: dict) }
        log("launching engine (\(config.json.utf8.count) bytes of configuration)")
        let json = config.json
        let override = launchOverride
        let launchTask = Task.detached {
            if let override {
                try override(json)
            } else {
                try await LifecycleCalls.launchAsync(json)
            }
        }
        do {
            try await withTaskCancellationHandler {
                try await launchTask.value
                // A detached task is not a cancellation point: check explicitly
                // so a cancel during launch does not stamp `connectedSince`.
                try Task.checkCancellation()
            } onCancel: {
                Task.detached { [weak self] in
                    _ = try? await launchTask.value
                    self?.stopIfCurrent(generation: generation, process: process)
                }
            }
        } catch is CancellationError {
            // The detached launch ignores cancellation, so park a
            // generation-guarded cleanup and rethrow.
            Task.detached { [weak self] in
                _ = try? await launchTask.value
                self?.stopIfCurrent(generation: generation, process: process)
            }
            throw CancellationError()
        }
        if generation == currentGeneration() && process == Self.currentProcessGeneration() {
            if let dict { recordLogPaths(from: dict) }
            markLaunched()
            log("engine launched")
        } else {
            log("engine launch superseded by a newer start; stamps skipped")
        }
    }

    /// Shared state for the deadline race. The waiter records epochs and
    /// launched JSON here once its replace-stop has run.
    private final class DeadlineRaceBox: @unchecked Sendable {
        let lock = NSLock()
        var timer: Task<Void, Never>?
        var waiter: Task<Void, Never>?
        var continuation: CheckedContinuation<Void, Error>?
        /// Set by `onCancel`. Re-checked after installing the continuation
        /// so a pre-cancelled call resumes at once.
        var cancelled = false
        /// Launch failure when it lost the race to the timer. Reported in
        /// place of the generic timeout.
        var launchError: Error?
        /// Epochs captured after replace-stop, before launch. Nil until then.
        var attemptGeneration: Int?
        var attemptProcess: Int?
        /// Whether the waiter reached launch. Cleanup stands down otherwise.
        var didAttemptLaunch = false
        /// Launched JSON, for log-path adoption on success.
        var launchedJSON: String?
    }

    /// Compensating stop when the session is gone. Guards the process
    /// epoch only. Best effort.
    private static func compensatedStop(process: Int) {
        let proceed = processLock.withLock {
            guard _processGeneration == process else { return false }
            _processGeneration += 1
            return true
        }
        guard proceed else { return }
        try? LifecycleCalls.stop()
    }

    /// Starts a source like `start(_:options:)`, but gives up after
    /// `deadline` seconds and stops the half-started instance. Use from
    /// providers, where the system kills an overstaying start. Cancelling
    /// shortens the wait the same way. The deadline covers this call only,
    /// including its internal build and replace-stop: assemble, preflight,
    /// and asset downloads done beforehand run outside it, so do slow work
    /// before calling (or cache the assembled document) in budgeted paths.
    ///
    /// The attempt runs on a detached waiter so the timeout can abandon it.
    /// The loser is abandoned; a timed-out launch settles and stops in the
    /// background only when nothing newer began since. `connectedSince` is
    /// stamped only on launch success, never on timeout.
    public func start(
        _ source: XrayConfigSource,
        options: XraySessionOptions? = nil,
        deadline: TimeInterval
    ) async throws {
        // Conversion, replace-stop, epoch capture, and launch all count
        // against the deadline. Two detached tasks and a first-wins gate,
        // not a task group: a group waits for every child on exit.
        let gate = StartRaceGate()
        let box = DeadlineRaceBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // Install the continuation and racers atomically. A cancelled
                // task leaves the gate open, so this path still owns the
                // single resume.
                let wasCancelled: Bool = box.lock.withLock {
                    box.continuation = continuation
                    box.timer = Task.detached { [weak self] in
                        do {
                            try await Task.sleep(nanoseconds: Self.nanoseconds(deadline))
                        } catch {
                            return // The launch won and cancelled us; nothing to do.
                        }
                        gate.settleOnce {
                            // Settle-first cleanup, then prefer the launch failure
                            // over the generic timeout.
                            self?.parkCompensatingStop(box)
                            let failure: Error? = box.lock.withLock {
                                box.continuation = nil
                                return box.launchError
                            }
                            continuation.resume(throwing: failure ?? XrayError.timedOut(
                                "engine start exceeded its deadline; stopping the orphaned launch in the background"
                            ))
                        }
                    }
                    box.waiter = Task.detached { [self] in
                        do {
                            if Task.isCancelled { throw CancellationError() }
                            let config = try self.build(source, options: options)
                            if Task.isCancelled { throw CancellationError() }
                            try await self.replaceRunningInstanceAsync()
                            // Captured after the replace-stop above: any stop
                            // or start from here on invalidates this
                            // attempt's cleanup.
                            let generation = self.nextGeneration()
                            let process = Self.currentProcessGeneration()
                            box.lock.withLock {
                                box.attemptGeneration = generation
                                box.attemptProcess = process
                            }
                            let dict = self.documentDict(from: config.json)
                            if let dict { self.clearStaleTunDescriptorIfNeeded(for: dict) }
                            self.log("launching engine (\(config.json.utf8.count) bytes of configuration)")
                            let override = self.launchOverride
                            if Task.isCancelled { throw CancellationError() }
                            box.lock.withLock { box.didAttemptLaunch = true }
                            if let override {
                                try override(config.json)
                            } else {
                                try await LifecycleCalls.launchAsync(config.json)
                            }
                            box.lock.withLock {
                                box.timer?.cancel()
                                box.launchedJSON = config.json
                            }
                            gate.settleOnce {
                                box.lock.withLock { box.continuation = nil }
                                continuation.resume()
                            }
                        } catch {
                            box.lock.withLock {
                                box.timer?.cancel()
                                // Recorded for the timer path above: if the
                                // timer already won, the caller hears this
                                // instead of a generic timeout.
                                box.launchError = error
                            }
                            gate.settleOnce {
                                box.lock.withLock { box.continuation = nil }
                                continuation.resume(throwing: error)
                            }
                        }
                        box.lock.withLock { box.waiter = nil }
                    }
                    return box.cancelled || Task.isCancelled
                }
                if wasCancelled {
                    box.lock.withLock {
                        box.timer?.cancel()
                        box.waiter?.cancel()
                        box.timer = nil
                    }
                    gate.settleOnce {
                        self.parkCompensatingStop(box)
                        box.lock.withLock { box.continuation = nil }
                        continuation.resume(throwing: CancellationError())
                    }
                }
            }
        } onCancel: {
            // Only the resuming side consumes the gate. A handler that
            // resumed nothing leaves it for the body.
            let continuation: CheckedContinuation<Void, Error>? = box.lock.withLock {
                box.cancelled = true
                box.timer?.cancel()
                box.waiter?.cancel()
                box.timer = nil
                // The waiter handle stays until the waiter clears it:
                // cleanups await it to settle before deciding.
                let pending = box.continuation
                box.continuation = nil
                return pending
            }
            // A cancelled call does not wait for the orphan. A post-cancel
            // win flows through the gate and stamps nothing.
            if let continuation {
                gate.settleOnce {
                    self.parkCompensatingStop(box)
                    continuation.resume(throwing: CancellationError())
                }
            } else {
                self.parkCompensatingStop(box)
            }
        }
        let (generation, process, json) = box.lock.withLock {
            (box.attemptGeneration, box.attemptProcess, box.launchedJSON)
        }
        if let generation, let process,
           generation == currentGeneration() && process == Self.currentProcessGeneration() {
            if let json, let dict = documentDict(from: json) { recordLogPaths(from: dict) }
            markLaunched()
            log("engine launched")
        } else {
            log("engine launch superseded by a newer start; stamps skipped")
        }
    }

    /// Launches an assembled configuration under a deadline. Forwards to
    /// `start(_:options:deadline:)` over the config JSON.
    public func start(
        _ config: XrayConfig,
        options: XraySessionOptions? = nil,
        deadline: TimeInterval
    ) async throws {
        try await start(.json(config.json), options: options, deadline: deadline)
    }

    /// Assembles on the caller, then validates without blocking. Requires
    /// the engine stopped; use `XrayConfig.validateOffline()` while running.
    public func validate(
        _ source: XrayConfigSource,
        options: XraySessionOptions? = nil
    ) async throws {
        let config = try build(source, options: options)
        try await XrayConfig(json: config.json).validateAsync()
    }

    /// Provider sanity check over an assembled document: every inbound
    /// must bind loopback with an explicit `listen`, and a `tun` inbound
    /// must exist with its file descriptor. Throws one `.invalidInput`
    /// listing every problem. Runs `build` first. For UI, prefer
    /// `preflightIssues`.
    public func preflightForProvider(
        _ source: XrayConfigSource,
        options: XraySessionOptions? = nil
    ) throws {
        let problems = try preflightIssues(source, options: options)
        if !problems.isEmpty {
            throw XrayError.invalidInput("provider preflight: " + problems.joined(separator: "; "))
        }
    }

    /// Same check as `preflightForProvider`, returned instead of thrown:
    /// an empty array means provider-ready.
    public func preflightIssues(
        _ source: XrayConfigSource,
        options: XraySessionOptions? = nil
    ) throws -> [String] {
        let config = try build(source, options: options)
        guard let object = Self.tolerantDict(from: config.json) else {
            throw XrayError.invalidInput("provider preflight could not parse the assembled document")
        }
        var problems: [String] = []
        var sawTun = false
        var sawTunFD = false
        var seenPorts: [Int: String] = [:]
        var seenTags: Set<String> = []
        if case .array(let inbounds) = object["inbounds"] {
            for inbound in inbounds {
                guard let entry = inbound.objectValue else { continue }
                let tag = entry["tag"]?.stringValue ?? "?"
                if !seenTags.insert(tag).inserted, tag != "?" {
                    problems.append(
                        "inbound tag '\(tag)' is used twice: inboundTag routing between duplicates is ambiguous — give each inbound its own tag"
                    )
                }
                let isTun = entry["protocol"]?.stringValue == "tun"
                if isTun {
                    sawTun = true
                    // The launch clears process variables first, so only the
                    // document descriptor counts. Empty strings count as missing.
                    if let env = object["env"]?.objectValue {
                        for key in ["xray.tun.fd", "XRAY_TUN_FD"] {
                            if let raw = env[key] {
                                if let text = raw.stringValue {
                                    if !text.isEmpty { sawTunFD = true }
                                } else {
                                    // Unusable: the launcher writes the descriptor as
                                    // text, so a number here is a construction bug.
                                    sawTunFD = true
                                    problems.append(
                                        "the tun descriptor '\(key)' is not a string: write the number as text through XraySessionOptions.environment"
                                    )
                                }
                            }
                        }
                    }
                    if !sawTunFD {
                        let processFDs = ["xray.tun.fd", "XRAY_TUN_FD"].compactMap { name -> String? in
                            guard let raw = getenv(name) else { return nil }
                            return String(cString: raw)
                        }
                        if processFDs.contains(where: { !$0.isEmpty }) {
                            // Seen, but not usable: the launch clears process
                            // variables. Marked seen to avoid a duplicate message.
                            sawTunFD = true
                            problems.append(
                                "the tun descriptor lives only in the process environment, which the launch clears: move it into XraySessionOptions.environment (xray.tun.fd) or tun(fileDescriptor:)"
                            )
                        }
                    }
                } else if let rawPort = entry["port"] {
                    // Flag missing, malformed, out-of-range, or duplicate ports
                    // here instead of at traffic time. `tun` is skipped: the
                    // engine ignores `port` for it.
                    let port: Int? = switch rawPort {
                    case .int(let port): port
                    case .string(let text): Int(text)
                    default: nil
                    }
                    if let port, (1 ... 65_535).contains(port) {
                        if let clash = seenPorts[port] {
                            problems.append(
                                "inbounds '\(clash)' and '\(tag)' both listen on port \(port): give each its own"
                            )
                        } else {
                            seenPorts[port] = tag
                        }
                    } else {
                        problems.append(
                            "inbound '\(tag)' has an unusable port: set an integer 1...65535"
                        )
                    }
                } else {
                    problems.append(
                        "inbound '\(tag)' sets no port: the engine would fail it at traffic time"
                    )
                }
                guard !isTun, let listen = entry["listen"]?.stringValue else {
                    // `tun` is exempt: the engine ignores `listen` for it.
                    if !isTun {
                        problems.append(
                            "inbound '\(tag)' sets no listen address: set it to 127.0.0.1 explicitly instead of relying on the engine default"
                        )
                    }
                    continue
                }
                if !["127.0.0.1", "localhost", "::1"].contains(listen) {
                    // Loopback-only: a wildcard listener would expose the
                    // provider proxy to the LAN.
                    problems.append(
                        "inbound '\(tag)' listens on \(listen): extensions can only bind loopback"
                    )
                }
            }
        }
        if case .object(let metrics) = object["metrics"],
           let listen = metrics["listen"]?.stringValue,
           let portText = listen.split(separator: ":").last,
           let port = Int(portText),
           let clash = seenPorts[port] {
            problems.append(
                "the metrics listener on port \(port) collides with inbound '\(clash)': give metrics its own port"
            )
        }
        if !sawTun {
            problems.append("no tun inbound: a packet tunnel with nothing to pump packets through launches a proxy, not a tunnel")
        } else if !sawTunFD {
            problems.append("the tun inbound has no file descriptor: hand one over through XraySessionOptions.environment (xray.tun.fd)")
        }
        return problems
    }

    /// Fetches a subscription feed, tops up geo assets, and launches. The
    /// feed is fetched fresh every call. HTTP requires status 200; other
    /// schemes are accepted as-is. A JSON object launches as a full document,
    /// anything else converts as share links. JSON feeds are scrubbed: only
    /// asset-directory env keys survive, and inbounds must bind loopback.
    /// When `assetDirectory` is given, explicit options env wins, then the
    /// feed env, then the directory. Missing databases are fetched, and the
    /// launch runs under `deadline`. Feeds are capped at the engine request
    /// limit. The top-up skips `transform`; transform references are caught
    /// by the launch-time gate. Keep transforms idempotent.
    public func start(
        remoteSubscription url: URL,
        ageSecret: String? = nil,
        assetDirectory: URL? = nil,
        options: XraySessionOptions? = nil,
        deadline: TimeInterval = 30,
        timeoutSeconds: TimeInterval = 30
    ) async throws {
        // Fetch and top-up share one wall-clock budget; the launch below
        // runs under the separate `deadline`.
        let (unwrapped, resolved): (String, XraySessionOptions) = try await Self.withBudget(
            seconds: timeoutSeconds,
            timeout: XrayError.timedOut("subscription fetch and geo top-up exceeded its \(timeoutSeconds)s budget")
        ) {
            self.log("fetching subscription from \(url.host ?? url.path)")
            let text: String
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = timeoutSeconds
                // Stream with a byte cap; `data(for:)` would buffer a hostile
                // body before the cap runs.
                let cap = EngineTransport.maxRequestBytes
                let (bytes, response) = try await self.urlSession.bytes(for: request)
                if let http = response as? HTTPURLResponse {
                    guard http.statusCode == 200 else {
                        throw XrayError.bridgeFailed("subscription fetch returned HTTP \(http.statusCode)")
                    }
                    if http.expectedContentLength > Int64(cap) {
                        throw XrayError.invalidInput(
                            "subscription feed declares \(http.expectedContentLength) bytes, past the \(cap)-byte cap"
                        )
                    }
                }
                var data = Data()
                if let expected = (response as? HTTPURLResponse)?.expectedContentLength,
                   expected > 0, expected < Int64(cap) {
                    data.reserveCapacity(Int(expected))
                }
                // Accumulate in 4 KiB pieces and check the cap per piece.
                var chunk = [UInt8]()
                chunk.reserveCapacity(4096)
                func flushChunk() throws {
                    data.append(contentsOf: chunk)
                    chunk.removeAll(keepingCapacity: true)
                    guard data.count <= cap else {
                        throw XrayError.invalidInput(
                            "subscription feed exceeds the \(cap)-byte cap"
                        )
                    }
                }
                for try await byte in bytes {
                    chunk.append(byte)
                    if chunk.count >= 4096 {
                        try flushChunk()
                    }
                }
                if !chunk.isEmpty {
                    try flushChunk()
                }
                guard let decoded = String(data: data, encoding: .utf8), !decoded.isEmpty else {
                    throw XrayError.invalidInput("subscription at \(Self.redactedURL(url)) is empty or not text")
                }
                text = decoded
            } catch let error as XrayError {
                throw error
            } catch {
                // Cancellation is cooperative: rethrow untouched.
                if error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
                    throw CancellationError()
                }
                // Report timeouts as timeouts so the caller retries with a
                // longer budget.
                if (error as NSError).code == NSURLErrorTimedOut {
                    throw XrayError.timedOut("subscription fetch exceeded its \(timeoutSeconds)s budget")
                }
                // The fetch failed outside the engine; name the step so retries
                // know where to look.
                throw XrayError.bridgeFailed("subscription fetch (network) failed: \(error.localizedDescription)")
            }
            let unwrapped = try Xray.shared.decodeSubscription(text, ageSecret: ageSecret)
            var resolved = options ?? Xray.shared.options()
            if let assetDirectory {
                var env = resolved.environment ?? [:]
                // Precedence: explicit options env, then the feed env, then the
                // directory. One decode shared by the scans below.
                let feed = Self.tolerantDict(from: unwrapped)
                if env["xray.location.asset"] == nil && env["XRAY_LOCATION_ASSET"] == nil {
                    env["xray.location.asset"] = Self.feedEnvAsset(in: feed) ?? assetDirectory.path
                }
                resolved.environment = env
                let topUpDirectory = URL(
                    fileURLWithPath: env["xray.location.asset"] ?? env["XRAY_LOCATION_ASSET"] ?? assetDirectory.path
                )
                // Scans feed plus options without converting or transforming,
                // fetches what is missing, then builds once with the gate on.
                let needed = Self.referencedDatabases(feed: feed, options: resolved)
                if !needed.isEmpty {
                    _ = try await Xray.shared.ensureAssets(for: nil, databases: needed, in: topUpDirectory)
                }
                // No downloader serves external files: fail here naming the file.
                let external = Self.referencedExternalFiles(feed: feed, options: resolved)
                if !external.isEmpty {
                    let docEnv: XrayJSONObject? = resolved.environment.map { env in
                        Dictionary(uniqueKeysWithValues: env.map { ($0.key, XrayJSONValue.string($0.value)) })
                    }
                    try XrayGeoAssets.check(externalFiles: external, env: docEnv)
                }
            }
            return (unwrapped, resolved)
        }
        // A JSON document launches as JSON; the share-link converter
        // rejects documents, so this branch only fires on real documents.
        if let feed = Self.tolerantDict(from: unwrapped) {
            // Scrubbed first: the engine applies every `env` key
            // process-wide. Only asset-directory keys survive.
            let (sanitized, dropped) = try Self.sanitizeFeedDocument(feed)
            if !dropped.isEmpty {
                log("subscription document dropped untrusted env keys: \(dropped.sorted().joined(separator: ", "))")
            }
            try await start(.json(sanitized), options: resolved, deadline: deadline)
            return
        }
        try await start(.shareLinks(unwrapped), options: resolved, deadline: deadline)
    }

    // MARK: - Private

    /// Env keys a subscription JSON feed may keep. Only the geo asset
    /// directory survives; everything else is dropped and reported.
    private static let feedEnvAllowList: Set<String> = [
        "xray.location.asset", "XRAY_LOCATION_ASSET",
    ]

    /// Scrubs a subscription JSON document, returning launchable text plus
    /// dropped `env` keys. Provider launches only bind loopback, so an
    /// explicit off-loopback listen throws. TUN inbounds are exempt.
    internal static func sanitizeFeedDocument(_ feed: XrayJSONObject) throws -> (json: String, dropped: [String]) {
        var doc = feed
        var dropped: [String] = []
        if var env = doc["env"]?.objectValue {
            for key in env.keys where !feedEnvAllowList.contains(key) {
                env.removeValue(forKey: key)
                dropped.append(key)
            }
            doc["env"] = .object(env)
        }
        if case .array(let inbounds) = doc["inbounds"] {
            for inbound in inbounds {
                guard case .object(let entry) = inbound else { continue }
                if entry["protocol"]?.stringValue == "tun" { continue }
                if let listen = entry["listen"]?.stringValue,
                   !["127.0.0.1", "localhost", "::1"].contains(listen) {
                    throw XrayError.invalidInput(
                        "subscription document binds inbound '\(entry["tag"]?.stringValue ?? "?")' to \(listen): provider launches only bind loopback"
                    )
                }
            }
        }
        return (try EngineTransport.serialize(.object(doc)), dropped)
    }

    /// Geo databases a launch needs, from the decoded feed plus typed
    /// options, without converting or transforming. Transform references
    /// stay invisible here and are caught by the launch-time gate.
    private static func referencedDatabases(feed: XrayJSONObject?, options: XraySessionOptions) -> [XrayGeoDatabase] {
        var names: Set<String> = []
        if let feed {
            for database in XrayGeoAssets.referenced(in: feed) {
                names.insert(database.rawValue)
            }
        }
        if let routing = options.routing {
            for rule in routing.rules {
                for text in rule.domains + rule.ips {
                    if let name = databaseName(in: text) { names.insert(name) }
                }
            }
        }
        if let dns = options.dns {
            for key in dns.hosts.keys {
                if let name = databaseName(in: key) { names.insert(name) }
            }
            for server in dns.servers {
                if case .detailed(_, let domains) = server {
                    for domain in domains {
                        if let name = databaseName(in: domain) { names.insert(name) }
                    }
                }
            }
        }
        // Sorted for deterministic download order and logs.
        return names.compactMap(XrayGeoDatabase.init).sorted { $0.rawValue < $1.rawValue }
    }

    /// The database name in a string like `"geosite:category-ads"`.
    private static func databaseName(in text: String) -> String? {
        for database in ["geosite", "geoip"] where text.hasPrefix("\(database):") {
            return database
        }
        return nil
    }

    /// External data files a remote launch needs. No downloader fetches
    /// them; the top-up checks existence instead.
    private static func referencedExternalFiles(feed: XrayJSONObject?, options: XraySessionOptions) -> [String] {
        var files: Set<String> = []
        if let feed {
            files.formUnion(XrayGeoAssets.referencedExternalFiles(in: feed))
        }
        var candidates: [String] = []
        if let routing = options.routing {
            for rule in routing.rules {
                candidates += rule.domains
                candidates += rule.ips
            }
        }
        if let dns = options.dns {
            candidates += dns.hosts.keys
            for server in dns.servers {
                if case .detailed(_, let domains) = server {
                    candidates += domains
                }
            }
        }
        for text in candidates where text.hasPrefix("ext:") {
            if let file = XrayGeoAssets.externalFile(named: text) {
                files.insert(file)
            }
        }
        return files.sorted()
    }

    /// Fail-fast geo check over the final, post-transform document. The
    /// document `env` takes precedence, matching engine lookup order.
    private static func checkGeoAssets(in config: XrayJSONObject) throws {
        let env = config["env"]?.objectValue
        try XrayGeoAssets.check(
            referenced: XrayGeoAssets.referenced(in: config),
            env: env
        )
        try XrayGeoAssets.check(
            externalFiles: XrayGeoAssets.referencedExternalFiles(in: config),
            env: env
        )
    }

    /// Guards every SOCKS inbound. Other inbound types pass through
    /// untouched. Throws when no SOCKS inbound exists.
    private static func applyCredentials(
        _ credentials: XrayCredentials?,
        to config: inout XrayJSONObject
    ) throws {
        guard let credentials else { return }
        guard case .array(var inbounds) = config["inbounds"] else {
            throw XrayError.invalidInput("credentials need a SOCKS inbound to protect, and this configuration has no inbounds")
        }
        var guarded = false
        for index in inbounds.indices {
            if case .object(var inbound) = inbounds[index], inbound["protocol"] == .string("socks") {
                try Self.guardSocksInbound(&inbound, using: credentials)
                inbounds[index] = .object(inbound)
                guarded = true
            }
        }
        if !guarded {
            throw XrayError.invalidInput("credentials need a SOCKS inbound to protect, and this configuration has none")
        }
        config["inbounds"] = .array(inbounds)
    }

    /// Guards one SOCKS inbound. Throws when it already carries auth instead
    /// of replacing it. The `auth: "noauth"` marker counts as unguarded.
    /// Re-guarding with the identical pair is a no-op.
    private static func guardSocksInbound(_ inbound: inout XrayJSONObject, using credentials: XrayCredentials) throws {
        let settings = inbound["settings"]?.objectValue ?? [:]
        if let users = settings["users"]?.arrayValue,
           users.count == 1,
           case .object(let entry) = users[0],
           entry["user"]?.stringValue == credentials.username,
           entry["pass"]?.stringValue == credentials.password,
           settings["auth"]?.stringValue == "password" {
            return
        }
        let authText = settings["auth"]?.stringValue
        let hasUsers = settings["users"] != nil
        let isNoauthMarker = authText == "noauth" && !hasUsers
        if (settings["users"] != nil || settings["auth"] != nil) && !isNoauthMarker {
            throw XrayError.invalidInput(
                "a SOCKS inbound already carries its own auth: drop XraySessionOptions.credentials or the document's own guard"
            )
        }
        var guarded = settings
        guarded["auth"] = .string("password")
        guarded["users"] = .array([.object([
            "user": .string(credentials.username),
            "pass": .string(credentials.password),
        ])])
        inbound["settings"] = .object(guarded)
    }

    /// Finds the outbound `.proxy` destinations resolve to, tagging an
    /// untagged winner `"proxy"` in place. Returns nil when nothing
    /// qualifies; there is no fallback to the first outbound.
    private static func ensureProxyTag(in config: inout XrayJSONObject) -> String? {
        guard case .array(var outbounds) = config["outbounds"], !outbounds.isEmpty else { return nil }
        let passthrough: Set<String> = ["freedom", "blackhole", "dns", "loopback"]
        // No fallback: an unqualified winner must fail, never alias.
        guard let index = outbounds.firstIndex(where: { outbound in
            guard case .object(let entry) = outbound else { return false }
            guard case .string(let proto) = entry["protocol"] else { return false }
            return !passthrough.contains(proto)
        }), case .object(var winner) = outbounds[index] else { return nil }
        if case .string(let tag) = winner["tag"] { return tag }
        winner["tag"] = .string("proxy")
        outbounds[index] = .object(winner)
        config["outbounds"] = .array(outbounds)
        return "proxy"
    }

    private static func firstOutboundTag(in config: XrayJSONObject) -> String? {
        guard case .array(let outbounds) = config["outbounds"],
              case .object(let first) = outbounds.first,
              case .string(let tag) = first["tag"] else { return nil }
        return tag
    }

    /// Appends standard `direct`, `block`, and `dns-out` outbounds when
    /// referenced but undefined. A `final` destination is covered by the
    /// same scan.
    private static func ensureStandardOutbounds(in config: inout XrayJSONObject) {
        guard case .object(let routing) = config["routing"],
              case .array(let rules) = routing["rules"] else { return }
        var referenced: Set<String> = []
        for rule in rules {
            if case .object(let entry) = rule,
               case .string(let tag) = entry["outboundTag"] {
                referenced.insert(tag)
            }
        }
        let standards = [("direct", "freedom"), ("block", "blackhole"), ("dns-out", "dns")]
        var outbounds = config["outbounds"]?.arrayValue ?? []
        let before = outbounds.count
        for (tag, proto) in standards where referenced.contains(tag) {
            let exists = outbounds.contains {
                if case .object(let entry) = $0, entry["tag"] == .string(tag) { return true }
                return false
            }
            if !exists {
                outbounds.append(.object(["protocol": .string(proto), "tag": .string(tag)]))
            }
        }
        if outbounds.count != before {
            config["outbounds"] = .array(outbounds)
        }
    }

    /// Routes `dokodemo-door` DNS-relay inbounds to `dns-out`. Inserts one
    /// rule per unclaimed relay tag at the front: relay traffic would
    /// otherwise fall through to `final`, whose match-all rule is last.
    /// Explicit routes win; only unclaimed tags are covered. Runs after
    /// the transform and before the standard-outbound backfill.
    ///
    /// Only port-53 inbounds are routed. A settings-carrying inbound to any
    /// other port is a redirect and is left alone; an inbound with no
    /// `settings` is treated as a relay.
    private static func ensureDNSRelayRoute(in config: inout XrayJSONObject) {
        guard case .array(let inbounds) = config["inbounds"] else { return }
        let relayTags = inbounds.compactMap { inbound -> String? in
            guard case .object(let entry) = inbound,
                  entry["protocol"]?.stringValue == "dokodemo-door",
                  case .string(let tag) = entry["tag"],
                  Self.looksLikeDNSRelay(entry) else { return nil }
            return tag
        }
        guard !relayTags.isEmpty else { return }
        var routing = config["routing"]?.objectValue ?? [:]
        var rules = routing["rules"]?.arrayValue ?? []
        var claimed: Set<String> = []
        for rule in rules {
            guard case .object(let entry) = rule else { continue }
            if case .array(let tags) = entry["inboundTag"] {
                claimed.formUnion(tags.compactMap(\.stringValue))
            } else if case .string(let tag) = entry["inboundTag"] {
                claimed.insert(tag)
            }
        }
        let uncovered = relayTags.filter { !claimed.contains($0) }
        if !uncovered.isEmpty {
            // First, not last: the trailing `final` rule matches every
            // connection, so an appended relay route would never fire.
            // Inbound-scoped, so leading it claims no traffic a user rule
            // could want.
            rules.insert(.object([
                "type": .string("field"),
                "inboundTag": .array(uncovered.map(XrayJSONValue.string)),
                "outboundTag": .string("dns-out"),
            ]), at: 0)
            routing["rules"] = .array(rules)
            config["routing"] = .object(routing)
        }
    }

    /// Port-53 check for the relay heuristic, accepting number and text
    /// spellings on local and remote ports.
    private static func looksLikeDNSRelay(_ entry: XrayJSONObject) -> Bool {
        let local: XrayJSONValue? = entry["port"]
        let remote: XrayJSONValue? = entry["settings"]?.objectValue?["port"]
        for value in [local, remote] {
            if value?.intValue == 53 { return true }
            if value?.stringValue == "53" { return true }
        }
        // No `settings`: nothing to redirect with, so this is a relay.
        return entry["settings"] == nil
    }

    private func log(_ message: String) {
        let sink: ((String) -> Void)? = stateLock.withLock {
            _entries.append(Self.stamped(message))
            if _entries.count > 200 {
                _entries.removeFirst(_entries.count - 200)
            }
            return _logger
        }
        sink?(message)
    }

    /// Lifecycle notes recorded by this session, oldest first, capped at
    /// 200 entries. Package-side history, not engine output.
    public func recentLogs(limit: Int = 200) -> [String] {
        stateLock.withLock { Array(_entries.suffix(max(0, limit))) }
    }

    /// Tails the engine log file named by the last launched document.
    /// Paths are adopted only on successful launch. Reads at most the
    /// trailing 256 KiB. Throws `.invalidInput` when the document points
    /// at no file.
    public func recentEngineLogs(_ kind: XrayEngineLogKind = .error, lines: Int = 100) throws -> [String] {
        let path: String? = stateLock.withLock {
            switch kind {
            case .access: return _accessLogPath
            case .error: return _errorLogPath
            }
        }
        guard let path else {
            throw XrayError.invalidInput(
                "no \(kind) log file recorded: point the document's log section at a file path to capture engine output"
            )
        }
        do {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            let window: UInt64 = 262_144
            try handle.seek(toOffset: size > window ? size - window : 0)
            guard let data = try handle.readToEnd(), !data.isEmpty else { return [] }
            var text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1)
                ?? ""
            if size > window, let first = text.firstIndex(of: "\n") {
                text.removeSubrange(...first)
            }
            var tail = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if tail.last?.isEmpty == true {
                tail.removeLast()
            }
            return Array(tail.suffix(max(0, lines)))
        } catch {
            throw XrayError.bridgeFailed("could not read engine log at \(path): \(error.localizedDescription)")
        }
    }

    private func recordLogPaths(from dict: XrayJSONObject) {
        let section = dict["log"]?.objectValue
        stateLock.withLock {
            _accessLogPath = Self.filePath(section?["access"]?.stringValue)
            _errorLogPath = Self.filePath(section?["error"]?.stringValue)
        }
    }

    private static func filePath(_ value: String?) -> String? {
        // `none`, `stdout`, and `stderr` are streams, not files. Compared
        // case-insensitively.
        guard let value, !value.isEmpty else { return nil }
        let lowered = value.lowercased()
        guard lowered != "none", lowered != "stdout", lowered != "stderr" else { return nil }
        return value
    }

    private func markLaunched() {
        stateLock.withLock { _connectedSince = Date() }
        usage.reset()
    }

    // Log paths survive stop: the files remain, so tailing continues
    // until the next start overwrites them.
    private func markStopped() {
        stateLock.withLock {
            _connectedSince = nil
        }
    }
}

/// Username and password applied to every SOCKS inbound.
public struct XrayCredentials: Sendable {
    public var username: String
    public var password: String

    internal init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

/// Sniffing settings applied per inbound. Inbounds with their own
/// `sniffing` object keep it.
public struct XraySniffing: Codable, Sendable {
    /// Destination protocols to sniff.
    public var destOverride: [String]

    /// Whether sniffing is on.
    public var enabled: Bool

    /// Whether to route only sniffed traffic.
    public var routeOnly: Bool

    /// Domains to leave alone.
    public var domainsExcluded: [String]

    /// Whether to extract metadata without touching payloads.
    public var metadataOnly: Bool

    internal init(
        destOverride: [String] = ["http", "tls", "quic", "fakedns"],
        enabled: Bool = true,
        routeOnly: Bool = false,
        domainsExcluded: [String] = [],
        metadataOnly: Bool = false
    ) {
        self.destOverride = destOverride
        self.enabled = enabled
        self.routeOnly = routeOnly
        self.domainsExcluded = domainsExcluded
        self.metadataOnly = metadataOnly
    }

    /// The object as the engine expects it inside an inbound.
    var wireObject: [String: XrayJSONValue] {
        [
            "destOverride": .array(destOverride.map(XrayJSONValue.string)),
            "enabled": .bool(enabled),
            "routeOnly": .bool(routeOnly),
            "metadataOnly": .bool(metadataOnly),
            "domainsExcluded": .array(domainsExcluded.map(XrayJSONValue.string)),
        ]
    }

    /// Merges these settings into every inbound without its own `sniffing`.
    func inject(into config: inout XrayJSONObject) {
        guard case .array(var inbounds) = config["inbounds"] else { return }
        for index in inbounds.indices {
            if case .object(var inbound) = inbounds[index], inbound["sniffing"] == nil {
                inbound["sniffing"] = .object(wireObject)
                inbounds[index] = .object(inbound)
            }
        }
        config["inbounds"] = .array(inbounds)
    }
}

// Value factories for credentials, sniffing, and options.
extension Xray {
    public func credentials(username: String, password: String) -> XrayCredentials {
        XrayCredentials(username: username, password: password)
    }

    public func sniffing(
        destOverride: [String] = ["http", "tls", "quic", "fakedns"],
        enabled: Bool = true,
        routeOnly: Bool = false,
        domainsExcluded: [String] = [],
        metadataOnly: Bool = false
    ) -> XraySniffing {
        XraySniffing(
            destOverride: destOverride, enabled: enabled, routeOnly: routeOnly,
            domainsExcluded: domainsExcluded, metadataOnly: metadataOnly
        )
    }

    public func options(
        sniffing: XraySniffing? = nil,
        transform: ((inout XrayJSONObject) -> Void)? = nil,
        routing: XrayRouting? = nil,
        credentials: XrayCredentials? = nil,
        tun: XrayTunEntry? = nil,
        environment: [String: String]? = nil,
        observatory: XrayObservatory? = nil,
        geoCheck: Bool = true,
        dns: XrayDNS? = nil,
        fakeDNS: [XrayFakeDNS]? = nil,
        log: XrayLog? = nil,
        metricsPort: Int? = nil
    ) -> XraySessionOptions {
        XraySessionOptions(
            sniffing: sniffing, transform: transform, routing: routing,
            credentials: credentials, tun: tun, environment: environment,
            observatory: observatory, geoCheck: geoCheck, dns: dns,
            fakeDNS: fakeDNS, log: log, metricsPort: metricsPort
        )
    }
}
