import Foundation

// App-facing session over the engine: owns one launch lifecycle, assembles
// configurations from JSON or share links, and offers the hooks integrators
// always end up needing (inspect-before-run, last-minute tweaks, log sink).
// The static `Xray` API is the thin binding underneath; this is the layer a
// VPN app holds onto.

/// Knobs for `build` and `start`. Everything defaults to plain proxy
/// mode, so `session.start(.json(text))` behaves exactly as before.
public struct XraySessionOptions {
    /// XraySniffing injected into inbounds that lack their own settings.
    public var sniffing: XraySniffing?

    /// Last-minute document patch, applied after everything else.
    public var transform: ((inout XrayJSONObject) -> Void)?

    /// A complete routing section, written verbatim. Replaces any
    /// routing section already in the document.
    public var routing: XrayRouting?

    /// Username + password guarding the local SOCKS entry points.
    /// Only SOCKS inbounds are touched; other inbound types pass
    /// through unchanged.
    public var credentials: XrayCredentials?

    /// Device-wide capture through the engine's own TUN inbound (see
    /// `XrayTunEntry` and the TUN section in the README). Assembling
    /// appends a `protocol: tun` inbound and, when the entry carries
    /// a file descriptor, merges `xray.tun.fd` into the document's
    /// `env`. Nil means proxy mode: no TUN inbound, no `env` key.
    /// Launch the result where the interface lives, inside the
    /// NetworkExtension on iOS, in the app on macOS.
    public var tun: XrayTunEntry?

    /// Extra document environment entries, merged into `env` before
    /// the TUN descriptor is applied. The engine turns `env` into
    /// its own process environment at launch. It is the documented carrier
    /// for `xray.location.asset` (geo database lookup directory),
    /// `xray.location.cert`, and similar engine settings. Keys here
    /// never overwrite ones already in the document.
    public var environment: [String: String]?

    /// Per-outbound health probing: writes the `observatory` section
    /// the engine needs, and feeds `XrayTrafficSnapshot.observatory` when
    /// `metricsPort` is also set. The engine probes every outbound
    /// whose tag matches a `subjectSelector` prefix through the
    /// network, so a short interval costs live requests. Nil means
    /// no probing.
    public var observatory: XrayObservatory?

    /// Whether assembling checks that geo databases referenced by the
    /// routing (`geosite:`) or dns (`geosite:` / `geoip:`) sections
    /// actually exist next to the engine, before anything launches.
    /// The engine only complains at traffic time otherwise. Rules
    /// naming plain domains or IPs never trigger it. Default true.
    public var geoCheck: Bool

    /// A dns section, written verbatim. Replaces any dns section
    /// already in the document.
    public var dns: XrayDNS?

    /// XrayFakeDNS pools, written verbatim as the `fakedns` array.
    /// Replaces any fakedns section already in the document.
    public var fakeDNS: [XrayFakeDNS]?

    /// A log section, written verbatim. Replaces any log section
    /// already in the document.
    public var log: XrayLog?

    /// XrayMetrics endpoint port. When set, the build adds a XrayMetrics
    /// listener on 127.0.0.1:`metricsPort`, an empty `stats` section,
    /// and the four `policy.system` stats switches, everything
    /// `XrayTrafficMonitor` needs to read live counters. Replaces any
    /// metrics section already in the document; existing policy keys
    /// are kept, the stats switches are turned on alongside them.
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

/// Which engine-written log file to tail (see `recentEngineLogs`).
public enum XrayEngineLogKind {
    case access
    case error
}

/// One launch lifecycle. Hold onto an instance for as long as its engine
/// should live; stopping is explicit through `stop()`. Confine each
/// session to a single serial context: the engine calls underneath are
/// serialized, but interleaving two sessions' start/stop sequences from
/// different threads is a logic race this type does not referee.
/// Sessions are ownership handles, not isolated engines. Only one
/// instance runs per process, a new start replaces the old one, and a
/// superseded session's late-arriving success stamps nothing (its
/// generation lost). The async `logger` you hand to `newSession` runs
/// uncaptured from any lock, so it must be thread-safe itself when the
/// session is touched from several threads.
///
/// ```swift
/// let session = Xray.shared.newSession { print("[xray]", $0) }
/// try session.start(.shareLinks(pastedText), options: Xray.shared.options(
///     sniffing: Xray.shared.sniffing(),
///     transform: { $0["log"] = ["loglevel": "warning"] }
/// ))
/// ```
public final class XraySession: @unchecked Sendable {
    // Mutable state lives behind `stateLock`; the bridge calls underneath
    // are serialized by the transport lane. `@unchecked` is the honest
    // marking: `logger` runs on the caller's thread by design, so keep
    // each session on one serial context. Interleaving two sessions'
    // start/stop sequences from different threads is a logic race no
    // lock can referee.
    private let stateLock = NSLock()
    private var _logger: ((String) -> Void)?
    private var _entries: [String] = []
    private var _connectedSince: Date?
    private var _accessLogPath: String?
    private var _errorLogPath: String?
    /// Launch epoch: every start attempt and every stop bumps it, so a
    /// timed-out start's compensating stop can tell a stale timeout
    /// from the current instance and never kill a newer launch.
    private var _generation: Int = 0
    /// Process-wide launch epoch shared by every session. Sessions
    /// multiply (app plus provider, tests, previews) but the engine is
    /// one global instance, so a cleanup must also prove nothing else
    /// launched since. The per-session epoch alone can't see across
    /// sessions. Every start and every stop bumps it alongside the
    /// session epoch; a compensation only fires when both still match
    /// what it captured.
    private static let processLock = NSLock()
    private static var _processGeneration: Int = 0
    /// Timestamp formatting goes through one shared formatter, and
    /// `ISO8601DateFormatter` is not thread-safe: log lines arrive from
    /// user threads, detached cleanups, and concurrent sessions, so
    /// every format goes through this lock.
    private static let stampLock = NSLock()
    private static let stamp = ISO8601DateFormatter()
    private static func stamped(_ message: String) -> String {
        let prefix = stampLock.withLock { stamp.string(from: Date()) }
        return "\(prefix) \(message)"
    }

    /// Transport for feed fetches. `URLSession.shared` in production;
    /// tests swap in a stubbed configuration. Set once before the first
    /// fetch. Access is lock-guarded, but swapping it mid-fetch races
    /// the in-flight request, so treat it as set-once configuration.
    internal var urlSession: URLSession {
        get { stateLock.withLock { _urlSession } }
        set { stateLock.withLock { _urlSession = newValue } }
    }
    private var _urlSession: URLSession = .shared

    /// Test seam for the deadline start: replaces the bridge launch so
    /// the timeout path is deterministic (a hanging closure plus a
    /// short deadline). Same set-once discipline as `urlSession`.
    internal var launchOverride: (@Sendable (String) throws -> Void)? {
        get { stateLock.withLock { _launchOverride } }
        set { stateLock.withLock { _launchOverride = newValue } }
    }
    private var _launchOverride: (@Sendable (String) throws -> Void)?

    /// Receives lifecycle notes: what is launching, the byte count of the
    /// final JSON, engine answers. Set at init or any time after. Every
    /// note is also kept in the `recentLogs` ring buffer.
    public var logger: ((String) -> Void)? {
        get { stateLock.withLock { _logger } }
        set { stateLock.withLock { _logger = newValue } }
    }

    /// When the running instance came up, if one did. Nil before the
    /// first start and after every stop. The engine exposes no clock of
    /// its own, so this stamp is the uptime anchor. Pair it with traffic
    /// totals, which reset on every launch.
    public var connectedSince: Date? {
        stateLock.withLock { _connectedSince }
    }

    /// This session's data usage: outbound-side upload/download totals
    /// fed from a `XrayTrafficMonitor` poll loop via `advance`. Reset on
    /// every successful start, kept across `stop` so the disconnect
    /// report survives. The reference is stable, so hold it once:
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

    /// Assembles everything `start` would launch: conversion, environment,
    /// the tun inbound when set, the observatory section when set,
    /// sniffing, dns, fakedns, log, metrics, routing, credentials, then
    /// `transform` last so it can overrule anything, and finally the geo
    /// asset check. Use the result to inspect, persist, or diff
    /// before committing to a launch.
    ///
    /// The transform works on a typed tree (`XrayJSONObject`), so there
    /// is nothing to cast:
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
            // Idempotent: re-applying the same options must not duplicate
            // the inbound. Replace the entry with the same tag when present.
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
            // A custom tag the document never defines fails at runtime,
            // not at build, and the transform below can still add the
            // outbound, so this warns instead of throwing. Forward
            // references by design, typos by accident: read the line.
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
            // A match-all sitting above `final` starves it: every routed
            // connection is already claimed, so the final silently never
            // fires. Flag it. The problem is ordering, not engine behavior.
            // One is
            // enough: a single match-all above `final` already claims
            // everything the final would have caught.
            let matchAll = routing.rules.filter { $0.isMatchAll }
            if routing.final != nil && !matchAll.isEmpty {
                log("routing has \(matchAll.count) match-all rule(s) above `final`: they claim every connection, so the final never fires — move them below or narrow them")
            }
        }
        options.transform?(&dict)
        // Credentials run after the transform, so SOCKS inbounds the
        // transform adds are guarded too. Guarding before it left
        // exactly those open while claiming the configuration guarded.
        try Self.applyCredentials(options.credentials, to: &dict)
        // The relay route is checked after the transform runs, so relays
        // the transform adds are covered too, and standard outbounds are
        // backfilled after that, so a referenced `dns-out` always exists.
        // The check is idempotent, so an explicit route for the tag wins.
        Self.ensureDNSRelayRoute(in: &dict)
        Self.ensureStandardOutbounds(in: &dict)
        // Re-derived after the transform: it can add an `observatory`
        // section (or delete the metrics one) that the pre-transform
        // check above never saw. Probe answers publish on the metrics
        // endpoint, so an observatory without it reads empty forever.
        // The document's own metrics section counts. This is about
        // presence, not about who wrote it.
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
        // Backstop for tun documents the options above did not author:
        // a `tun` inbound from the source text or the transform with no
        // descriptor named gets an explicitly empty `xray.tun.fd`, so the
        // launch overwrites the descriptor an earlier TUN session left in
        // the engine's cached copy. See `XrayTunEntry.ensureEnvFD`.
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

    /// Launches an assembled configuration. Blocks until the engine is
    /// up, so prefer a background task (or the async variant) from UI code.
    /// Starting again while an instance runs replaces it: a live
    /// instance is stopped first, so the launch never fails with an
    /// already-running refusal. The log section's file paths are adopted
    /// only when the launch succeeds, so engine-file tailing follows
    /// this run. A failed launch keeps the previous run's tail.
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

    /// Launches an assembled configuration with options (environment,
    /// metrics port, geo gate). Same replace-first, adopt-on-success
    /// semantics as `start(_:)`. This is the form the rebuild recipe
    /// holds onto: the config plus the options it launched with.
    public func start(_ config: XrayConfig, options: XraySessionOptions? = nil) throws {
        try start(.json(config.json), options: options)
    }

    /// Launches JSON text exactly as given: no conversion, no sniffing,
    /// no transform. For fully pre-built configs you control end to end.
    /// One exception: a `tun` inbound with no descriptor named gets an
    /// explicitly empty `xray.tun.fd`, the same backstop `build` applies,
    /// so the launch cannot inherit a stale descriptor from the engine's
    /// cached copy. The log section's file paths are adopted only on
    /// success, so `recentEngineLogs` tails this run, never a failed
    /// attempt. Starting again replaces a running instance first.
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

    /// Assembles with `options` and validates the result, so you check
    /// exactly what would launch. The check runs inside the engine, so
    /// it needs the engine stopped. While running, validate the
    /// structure offline with `XrayConfig.validateOffline()` instead.
    public func validate(
        _ source: XrayConfigSource,
        options: XraySessionOptions? = nil
    ) throws {
        try build(source, options: options).validate()
    }

    /// Stops this process's running engine instance. Safe when idle: the
    /// engine still answers with success. The stop invalidates any
    /// timed-out start still settling in the background, so its
    /// compensating cleanup stands down instead of racing you. Same for
    /// a stop racing an unsettled launch on another task: the call
    /// below always wins the lane, so stop first, then confirm with
    /// `isRunning()`. No generation guard can make a
    /// stop wait for a launch still in flight.
    public func stop() throws {
        _ = nextGeneration()
        log("stopping engine")
        do {
            try LifecycleCalls.stop()
        } catch {
            // The engine state is uncertain now, but an uptime anchor
            // pointing at a possibly-dead engine is the worse lie: it
            // claims health and suppresses reconnects. Clear the stamp
            // (log paths survive for forensics) and rethrow, so the
            // caller knows the instance may still be running.
            markStopped()
            log("engine stop failed: \(error)")
            throw error
        }
        markStopped()
        log("engine stopped")
    }

    /// Whether an engine instance started earlier in this process is
    /// running.
    public func isRunning() throws -> Bool {
        return try LifecycleCalls.isRunning()
    }

    /// Bumps the session launch epoch (and the process epoch with it)
    /// and returns the new session generation. Every start path calls
    /// this; every guarded stamp compares against the captured value.
    private func nextGeneration() -> Int {
        let session = stateLock.withLock {
            _generation += 1
            return _generation
        }
        _ = Self.claimProcessGeneration()
        return session
    }

    /// The current launch epoch, for guarding post-launch stamps: a
    /// launch that resolves after a newer start or a stop must not
    /// stamp `connectedSince` or adopt log paths for an instance that
    /// is no longer current. Cross-session staleness is checked
    /// separately against the process epoch below.
    private func currentGeneration() -> Int {
        stateLock.withLock { _generation }
    }

    /// Bumps the process-wide launch epoch and returns the new value.
    /// Sessions multiply (app plus provider, tests, previews) but the
    /// engine is one global instance, so a cleanup must also prove
    /// nothing else launched since. Lock order is always stateLock
    /// before processLock, never the reverse.
    private static func claimProcessGeneration() -> Int {
        processLock.withLock {
            _processGeneration += 1
            return _processGeneration
        }
    }

    /// The current process-wide epoch, read under its lock.
    private static func currentProcessGeneration() -> Int {
        processLock.withLock { _processGeneration }
    }

    /// Decodes launch JSON back to its document, for post-launch
    /// adoption. Documents come out of `build`, so this only fails on
    /// programmer error. Nil means skip adoption, never throw. Falls
    /// back to a comment-stripped decode: the engine's loader accepts
    /// `//` and `/* */` comments, so a commented document the engine
    /// launches must clear stale fds and adopt log paths too. A
    /// strict-only decode would silently skip both. Shared with
    /// preflight, so a commented document passes the check the launch
    /// itself would pass.
    private func documentDict(from json: String) -> XrayJSONObject? {
        Self.tolerantDict(from: json)
    }

    /// Prepares a final document for a direct launch (no `build` runs on
    /// the `XrayConfig`/`rawJSON` paths): applies the tun-fd backstop so
    /// a hand-written tun document without `env` cannot inherit a stale
    /// descriptor from the engine's cached copy. Returns the input
    /// byte-identical when no tun inbound is present or a descriptor is
    /// already named; only the missing-key case re-serializes. Internal
    /// for the backstop tests.
    internal func prepareDirectJSON(_ json: String) -> String {
        guard let dict = Self.tolerantDict(from: json),
              XrayTunEntry.missingEnvFD(in: dict) else { return json }
        var fixed = dict
        XrayTunEntry.ensureEnvFD(in: &fixed)
        return (try? EngineTransport.serialize(.object(fixed))) ?? json
    }

    /// Strict decode first, comment-stripped fallback second, the one
    /// tolerant reader every launch-path scan uses.
    internal static func tolerantDict(from json: String) -> XrayJSONObject? {
        let data = Data(json.utf8)
        if let decoded = try? JSONDecoder().decode(XrayJSONValue.self, from: data),
           case .object(let dict) = decoded { return dict }
        guard let stripped = Self.strippingJSONComments(json),
              let decoded = try? JSONDecoder().decode(XrayJSONValue.self, from: Data(stripped.utf8)),
              case .object(let dict) = decoded else { return nil }
        return dict
    }

    /// Removes `//` line and `/* */` block comments outside string
    /// literals, mirroring what the engine's loader accepts. Escaped
    /// quotes inside strings are honored, so a `//` inside a value
    /// survives. Returns nil when quotes never close. Garbage in,
    /// no decode attempted.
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

    /// An asset directory named inside a JSON feed's own `env`, if any.
    /// A feed that pins its geodata in its own `env` JSON carries that
    /// directory with it. It applies only when neither the caller options
    /// nor an explicit asset directory already named one. Takes the once-decoded
    /// feed (nil for a raw link feed, which carries no `env`).
    internal static func feedEnvAsset(in feed: XrayJSONObject?) -> String? {
        guard case .object(let env) = feed?["env"] else { return nil }
        if let dir = env["xray.location.asset"]?.stringValue, !dir.isEmpty { return dir }
        if let dir = env["XRAY_LOCATION_ASSET"]?.stringValue, !dir.isEmpty { return dir }
        return nil
    }

    /// Host plus path without query or fragment for error text:
    /// subscription URLs normally carry the account token, and error
    /// text lands in app logs, crash reports, and support screenshots.
    /// The fetch log line already prints the host only.
    internal static func redactedURL(_ url: URL) -> String {
        let shown = (url.host ?? "") + url.path
        return shown.isEmpty ? "subscription" : shown
    }

    /// Clears a stale TUN descriptor from the process before launching
    /// a document that carries a TUN inbound but no descriptor of its
    /// own: the engine applies document `env` into its process at start
    /// and never unsets, so a descriptor left by an earlier TUN session
    /// would hijack this launch into reading a dead fd. Runs at launch,
    /// never at build. Inspecting a document must not touch process
    /// state. Swift never installs these variables itself, so anything
    /// found in the process is engine residue by definition: the
    /// document is the only carrier the launch honors, and a process
    /// value with no document counterpart is always cleared, never
    /// inherited.
    private func clearStaleTunDescriptorIfNeeded(for dict: XrayJSONObject) {
        guard case .array(let inbounds) = dict["inbounds"],
              inbounds.contains(where: { $0.objectValue?["protocol"]?.stringValue == "tun" }) else { return }
        let env = dict["env"]?.objectValue ?? [:]
        // Empty strings count as missing, same rule as preflight,
        // and so do non-string values, which preflight already flags
        // as a construction bug rather than a descriptor.
        let carriesFD = [env["xray.tun.fd"], env["XRAY_TUN_FD"]].contains {
            $0?.stringValue?.isEmpty == false
        }
        if !carriesFD {
            XrayTunEntry.clearStaleFileDescriptor()
        }
    }

    /// `Task.sleep(for:)` needs iOS 16; the nanosecond form is available on
    /// every supported OS version (floor iOS 15). Clamped: a negative
    /// deadline becomes zero, an absurd one saturates instead of
    /// trapping the `UInt64` conversion.
    private static func nanoseconds(_ seconds: TimeInterval) -> UInt64 {
        UInt64(min(max(seconds, 0), 1e9) * 1_000_000_000)
    }

    /// Races an operation against a wall-clock budget: whichever finishes
    /// first wins, the loser is cancelled, and the group scope waits for
    /// both before returning. The timer's throw is the budget error; the
    /// operation's own failure passes through untouched when it loses
    /// honestly. Used where an idle timeout is not enough: an idle timer
    /// restarts on every byte, so a dripping server holds the call
    /// forever. The overall budget does not restart.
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

    /// First-wins latch for the deadline race below. Two detached tasks
    /// (the timer, the launch waiter) share one continuation, and
    /// continuations trap on a second resume. The gate lets exactly one
    /// side through. Lock-disciplined like the rest of this type.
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

    /// Stops the instance left behind by a timed-out or cancelled start,
    /// but only when nothing newer began since, on this session or any
    /// other. A follow-up start or stop on this session bumps the
    /// session epoch; a start on another session bumps the process
    /// epoch; either way a stale compensation stands down instead of
    /// killing the current instance. The epoch is claimed (bumped) under
    /// the locks before stopping, so two racing compensations can't
    /// both fire: the second sees the claim and stands down. Best
    /// effort: errors are swallowed, success is logged.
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

    /// Parks the settle-first cleanup for a timed-out or cancelled deadline
    /// start: waits for the waiter to finish whatever step it is in, then
    /// stops what it launched, but only when nothing newer began since, on
    /// this session or any other. The waiter handle is read under the box
    /// lock and awaited outside it; the epochs are read after it settles.
    /// A waiter that failed in build or replace never launched, so the
    /// guard below stands down. When the session itself is already gone,
    /// the process-wide fallback reaps instead of leaking the orphan.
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

    /// Every start replaces: the engine holds one instance per process
    /// and launching over a live one throws, so a running instance is
    /// stopped first. Safe to call idle. The stop is skipped when
    /// nothing runs.
    private func replaceRunningInstance() throws {
        let running: Bool
        do {
            running = try LifecycleCalls.isRunning()
        } catch {
            // Never launch blind silently: if the probe itself failed,
            // log it and clear the stamp. The stop
            // inside `replaceRunningInstance` normally clears
            // it, and that stop never ran here, so without this an old
            // `connectedSince` would survive into a launch whose
            // engine state is unknown. The launch still proceeds: a
            // live engine answers the launch with a refusal the caller
            // can act on (stop, then retry), which beats deadlocking
            // every start on a broken probe.
            markStopped()
            log("engine state probe failed (\(error)); launching without knowing whether an instance runs")
            return
        }
        if running {
            try stop()
        }
    }

    /// Async variant of `replaceRunningInstance`: same replace-first
    /// semantics, but the probe and the stop suspend instead of parking
    /// a cooperative-pool thread in the lane. Async start paths use this;
    /// sync paths keep the blocking variant.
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

    /// Async variant of `stop()`: same epoch bump and stamps, but the
    /// lane wait suspends. See `replaceRunningInstanceAsync`.
    private func stopAsync() async throws {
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

    /// Assembles on the caller with `options` (build runs synchronously,
    /// like the sync variant), then replaces and launches without
    /// blocking: the lane waits suspend instead of parking a thread.
    /// Logging still runs on the caller's executor around the handoff.
    /// Starting again replaces a running instance first, like the sync
    /// variant.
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
                // Awaiting a detached task is not a cancellation point:
                // without this a cancel during the launch would be
                // ignored and the call would stamp `connectedSince` as if
                // nothing happened.
                try Task.checkCancellation()
            } onCancel: {
                Task.detached { [weak self] in
                    _ = try? await launchTask.value
                    self?.stopIfCurrent(generation: generation, process: process)
                }
            }
        } catch is CancellationError {
            // The detached launch doesn't inherit cancellation, so it
            // may still be settling: park a generation-guarded cleanup
            // that waits for the orphan to settle first, then stops it.
            // Stopping before the launch reaches the lane would let the
            // orphan land after us and run forever. A launch that
            // already failed needs no cleanup. The guards stand down on
            // their own, so only cancellation reaps. The `onCancel`
            // above already parked one; `stopIfCurrent` is epoch-guarded
            // so a second park stands down harmlessly.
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

    /// Box holding the deadline race's shared state: the timer and the
    /// launch waiter are created on one executor and cancelled from the
    /// cancellation handler on another, and the continuation is resumed
    /// exactly once from whichever side settles first. The waiter also
    /// records the attempt's epochs and launched document here once its
    /// replace-stop has run, so the timer cleanup and the caller's stamp
    /// both read the same values.
    private final class DeadlineRaceBox: @unchecked Sendable {
        let lock = NSLock()
        var timer: Task<Void, Never>?
        var waiter: Task<Void, Never>?
        var continuation: CheckedContinuation<Void, Error>?
        /// Set by `onCancel` when the task is cancelled before or during
        /// the race. The body re-checks it after installing the
        /// continuation so a pre-cancelled call resumes at once instead
        /// of hanging past its deadline.
        var cancelled = false
        /// The launch's own failure, when it lost the race to the
        /// timer: surfacing the engine's complaint beats reporting a
        /// generic timeout for a launch that had already failed.
        var launchError: Error?
        /// Epochs captured by the waiter after its replace-stop, before
        /// the launch. Nil until then: a timer that wins before this
        /// point waits for the waiter to settle and reads them after.
        var attemptGeneration: Int?
        var attemptProcess: Int?
        /// Whether the waiter reached the launch step. A build or replace
        /// failure means nothing was launched, so the cleanup stands down.
        var didAttemptLaunch = false
        /// The launched document's JSON, for the caller's log-path
        /// adoption on success.
        var launchedJSON: String?
    }

    /// Process-wide compensating stop for an orphaned launch whose session
    /// is already gone. The instance path (`stopIfCurrent`) also guards the
    /// session epoch, but a released session has no epochs left to check:
    /// no newer start can come from a dead session, so the process epoch
    /// alone decides. Runs no logger: there is no session to report to.
    /// Best effort, like the instance path.
    private static func compensatedStop(process: Int) {
        let proceed = processLock.withLock {
            guard _processGeneration == process else { return false }
            _processGeneration += 1
            return true
        }
        guard proceed else { return }
        try? LifecycleCalls.stop()
    }

    /// Starts a source like `start(_:options:)`, but gives up if the
    /// engine is not up within `deadline` (seconds) and stops the
    /// half-started instance before throwing. Use from providers, where the system
    /// kills a start that overstays its time budget. A thrown error is
    /// recoverable, a watchdog kill is not.
    ///
    /// The whole attempt runs on the waiter detached below (assemble,
    /// replace-stop, launch) so the timeout can truly abandon it: a
    /// child task would pin the group until the engine answered, which
    /// is exactly what the deadline refuses to wait for. The caller only
    /// parks on the continuation and returns within about `deadline` even
    /// when the lane is held elsewhere. If the
    /// deadline wins, the orphaned launch is left to settle and then
    /// stopped in the background, but only when nothing newer began
    /// since, so a follow-up start is never killed by a stale timeout.
    /// `connectedSince` is stamped only when the launch itself
    /// succeeded, never on the timeout path. Cancelling this call
    /// shortens the wait the same way: the timer and waiter stop, the
    /// caller gets `CancellationError` at once, and the same
    /// settle-first cleanup parks in the background.
    public func start(
        _ source: XrayConfigSource,
        options: XraySessionOptions? = nil,
        deadline: TimeInterval
    ) async throws {
        // The whole attempt, prelude included, runs on the waiter below
        // and races the timer: conversion, the replace-stop, the epoch
        // capture and the launch all count against the deadline, so a lane
        // held by another call cannot park the caller past its budget.
        // The caller only parks on the continuation. Race with two
        // detached tasks and a first-wins gate, deliberately not a task
        // group. A group waits for every child on exit, so a wedged launch
        // would wedge this call past the deadline: exactly what the
        // deadline exists to refuse. The loser is abandoned; a timed-out
        // launch settles on its own and is stopped in the background, but
        // only when nothing newer began since.
        let gate = StartRaceGate()
        let box = DeadlineRaceBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // Install the continuation and the racers atomically. When
                // the task was already cancelled, `onCancel` ran before we
                // got here: it set `cancelled` but resumed nothing (there
                // was no continuation yet) and deliberately left the gate
                // open, so this path still owns the single resume below.
                let wasCancelled: Bool = box.lock.withLock {
                    box.continuation = continuation
                    box.timer = Task.detached { [weak self] in
                        do {
                            try await Task.sleep(nanoseconds: Self.nanoseconds(deadline))
                        } catch {
                            return // The launch won and cancelled us; nothing to do.
                        }
                        gate.settleOnce {
                            // Settle-first cleanup (see `parkCompensatingStop`):
                            // wait for the waiter to finish whatever step it
                            // is in, then stop what it launched, but only
                            // when nothing newer began since. A build or
                            // replace failure means nothing launched, so
                            // there is nothing to stop.
                            self?.parkCompensatingStop(box)
                            // Prefer the launch's own failure when it
                            // already lost: a timed-out call reporting the
                            // engine's complaint beats a generic timeout.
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
            // Flag first so a pre-install cancel is seen by the body.
            // Only the side that actually resumes a continuation may
            // consume the gate; a handler that resumed nothing leaves it
            // for the body above.
            let continuation: CheckedContinuation<Void, Error>? = box.lock.withLock {
                box.cancelled = true
                box.timer?.cancel()
                box.waiter?.cancel()
                box.timer = nil
                // The waiter handle stays until the waiter itself clears
                // it: cleanups await it to settle before deciding.
                let pending = box.continuation
                box.continuation = nil
                return pending
            }
            // A cancelled call refuses to wait for the orphan. Same
            // settle-first cleanup as the timeout, then out at once.
            // A post-cancel win still flows through the gate below and
            // stamps nothing, because the continuation is already gone.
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

    /// Launches an assembled configuration under a deadline (seconds):
    /// the rebuild recipe's resume form, holding the config plus the
    /// options it launched with. Forwards to
    /// `start(_:options:deadline:)` over the config's JSON.
    public func start(
        _ config: XrayConfig,
        options: XraySessionOptions? = nil,
        deadline: TimeInterval
    ) async throws {
        try await start(.json(config.json), options: options, deadline: deadline)
    }

    /// Assembles on the caller, then validates the result without
    /// blocking it. Only the engine check runs detached, so the
    /// non-Sendable transform never crosses threads. Like the sync
    /// variant this needs the engine stopped; use
    /// `XrayConfig.validateOffline()` while running.
    public func validate(
        _ source: XrayConfigSource,
        options: XraySessionOptions? = nil
    ) async throws {
        let config = try build(source, options: options)
        try await XrayConfig(json: config.json).validateAsync()
    }

    /// Provider sanity check over an assembled document: every inbound
    /// must listen on loopback (an extension cannot bind public
    /// addresses) and carry an explicit `listen`, a `tun` inbound must
    /// exist and carry its file descriptor (a tunnel with nothing to
    /// pump packets through launches a proxy, not a tunnel). Throws one
    /// `.invalidInput` listing every problem found, so a single run
    /// surfaces the whole list. Runs `build` first, so the geo gate and
    /// every other assembly rule apply. For UI, prefer
    /// `preflightIssues`, which returns the same problems as values.
    public func preflightForProvider(
        _ source: XrayConfigSource,
        options: XraySessionOptions? = nil
    ) throws {
        let problems = try preflightIssues(source, options: options)
        if !problems.isEmpty {
            throw XrayError.invalidInput("provider preflight: " + problems.joined(separator: "; "))
        }
    }

    /// The same check as `preflightForProvider`, returned instead of
    /// thrown: an empty array means the document is provider-ready.
    /// Render each string next to its fix instead of parsing an error.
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
                    // The document env is the only carrier the launch
                    // honors: it clears the process variables first (the
                    // engine never unsets what an earlier start left),
                    // so a descriptor sitting only in the process would
                    // be wiped before the engine reads it. Without a
                    // document descriptor, the engine has no interface
                    // to read packets from. Empty strings count as
                    // missing on both sides.
                    if let env = object["env"]?.objectValue {
                        for key in ["xray.tun.fd", "XRAY_TUN_FD"] {
                            if let raw = env[key] {
                                if let text = raw.stringValue {
                                    if !text.isEmpty { sawTunFD = true }
                                } else {
                                    // Seen, but unusable: the launcher
                                    // writes the descriptor as text, and a
                                    // number here is a construction bug,
                                    // not a descriptor.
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
                            // Seen, but not usable: the launch clears the
                            // process variables, so only the document counts.
                            // Mark it seen to keep the generic missing-fd
                            // message below from doubling this one.
                            sawTunFD = true
                            problems.append(
                                "the tun descriptor lives only in the process environment, which the launch clears: move it into XraySessionOptions.environment (xray.tun.fd) or tun(fileDescriptor:)"
                            )
                        }
                    }
                } else if let rawPort = entry["port"] {
                    // Every non-tun inbound listens on a socket: flag a
                    // missing, malformed, out-of-range, or duplicate port
                    // here instead of at engine traffic time. `tun` is
                    // skipped deliberately. The engine ignores `port`
                    // for it, so flagging one would be noise.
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
                    // `tun` is exempt: the engine ignores `listen` for
                    // it, so demanding one would be noise. Every other
                    // inbound listens on a socket. Flag a missing one
                    // here instead of at engine traffic time.
                    if !isTun {
                        problems.append(
                            "inbound '\(tag)' sets no listen address: set it to 127.0.0.1 explicitly instead of relying on the engine default"
                        )
                    }
                    continue
                }
                if !["127.0.0.1", "localhost", "::1"].contains(listen) {
                    // Loopback-only is a policy, not an engine demand: the
                    // provider is a privileged tunnel, and a wildcard
                    // listener would expose the proxy to the LAN. Relax
                    // it only if you also take the LAN exposure.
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

    /// Fetches a subscription feed, unwraps it, tops up geo assets, and
    /// launches. This covers the whole provider start in one call. The feed is
    /// fetched fresh every call: nothing is cached, nothing
    /// auto-refreshes. `http(s)` requires status 200; anything else
    /// (including `file:` URLs, handy for tests and bundled feeds) is
    /// accepted as-is. A feed that parses as a JSON object launches as a
    /// full document; anything else converts as share links. A JSON feed
    /// is scrubbed before launch (only the asset-directory `env` keys
    /// survive; inbounds must bind loopback), because the feed comes from
    /// the network and the engine applies document `env` process-wide. When
    /// `assetDirectory` is given it becomes the
    /// download location unless something already named one: explicit
    /// options environment wins first, then an `xray.location.asset`
    /// inside the feed JSON's own `env`, then the directory itself.
    /// Missing referenced databases are fetched into it, and the launch
    /// then runs under `deadline` like
    /// `start(_:options:deadline:)`. Feeds are capped
    /// at the engine's own request limit (`timeoutSeconds` bounds the
    /// wait): a declared or actual body past it throws before anything
    /// is decoded, so a hostile feed can't park memory. The top-up scans
    /// the feed text and the typed options without running `transform`,
    /// so the launch assembles exactly once. References a transform
    /// would inject are still caught by the launch-time gate instead.
    /// Keep transforms idempotent regardless: assembly may run them in
    /// other paths.
    public func start(
        remoteSubscription url: URL,
        ageSecret: String? = nil,
        assetDirectory: URL? = nil,
        options: XraySessionOptions? = nil,
        deadline: TimeInterval = 30,
        timeoutSeconds: TimeInterval = 30
    ) async throws {
        // Fetch and geo top-up share one overall budget (`timeoutSeconds`),
        // enforced by a wall clock, not the request's idle timer: an idle
        // timer restarts on every byte, so a dripping server or mirror
        // would hold the call forever. The launch below runs under the
        // separate `deadline`, so the whole call ends within about
        // `timeoutSeconds` plus `deadline`.
        let (unwrapped, resolved): (String, XraySessionOptions) = try await Self.withBudget(
            seconds: timeoutSeconds,
            timeout: XrayError.timedOut("subscription fetch and geo top-up exceeded its \(timeoutSeconds)s budget")
        ) {
            self.log("fetching subscription from \(url.host ?? url.path)")
            let text: String
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = timeoutSeconds
                // Stream, don't buffer: `data(for:)` would park an entire
                // hostile body in memory before the cap below ever runs.
                // The cap is enforced per byte, so an unknown or lying
                // length can only cost the cap, never the machine.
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
                // Chunked: checking the cap per byte on a hostile multi-MB
                // body still walks every byte. Accumulate in 4 KiB pieces
                // and check per piece instead.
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
                // Cancellation is cooperative, never a fetch failure: rethrow
                // it untouched so callers can distinguish cancel from error.
                if error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
                    throw CancellationError()
                }
                // A timeout is a timeout: report it as one so the caller
                // retries with a longer budget instead of debugging a
                // document that was never even fetched.
                if (error as NSError).code == NSURLErrorTimedOut {
                    throw XrayError.timedOut("subscription fetch exceeded its \(timeoutSeconds)s budget")
                }
                // The taxonomy has five cases and this is the honest one:
                // the fetch failed outside the engine, and the step is
                // named so retries know where to look (XrayDNS, route,
                // server) instead of re-checking the document.
                throw XrayError.bridgeFailed("subscription fetch (network) failed: \(error.localizedDescription)")
            }
            let unwrapped = try Xray.shared.decodeSubscription(text, ageSecret: ageSecret)
            var resolved = options ?? Xray.shared.options()
            if let assetDirectory {
                var env = resolved.environment ?? [:]
                // Either spelling counts: the engine reads the dotted name
                // first and the underscore one second, so a caller-set
                // `XRAY_LOCATION_ASSET` already answers the lookup and must
                // not be overridden. Next wins a feed that pins its own
                // geodata in its JSON `env` (the databases travel with the
                // feed); the explicit directory is the last resort.
                // One decode for the whole top-up: the asset lookup and both
                // reference scans below share it, and the launch's own build
                // parses once more for validation. Two parses total of a
                // capped feed instead of four. A raw link feed decodes to
                // nil, which every scan below already treats as "no JSON".
                let feed = Self.tolerantDict(from: unwrapped)
                if env["xray.location.asset"] == nil && env["XRAY_LOCATION_ASSET"] == nil {
                    env["xray.location.asset"] = Self.feedEnvAsset(in: feed) ?? assetDirectory.path
                }
                resolved.environment = env
                let topUpDirectory = URL(
                    fileURLWithPath: env["xray.location.asset"] ?? env["XRAY_LOCATION_ASSET"] ?? assetDirectory.path
                )
                // Top up without assembling twice: scan the feed text plus
                // the typed options for geo references (no conversion, no
                // transform, no gate), fetch what is missing, then run the
                // single real build with the gate on.
                let needed = Self.referencedDatabases(feed: feed, options: resolved)
                if !needed.isEmpty {
                    _ = try await Xray.shared.ensureAssets(for: nil, databases: needed, in: topUpDirectory)
                }
                // External files have no downloader behind them: fail here,
                // naming the file and where it must be placed, instead of
                // launching into the gate's refusal a moment later.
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
        // A feed that is already a full JSON document launches as one: the
        // share-link converter drops JSON documents (verified live, like
        // vmess and wireguard links), so routing the feed through
        // `.shareLinks` would throw after the top-up above already ran.
        // A raw link feed never parses as a JSON object, so this branch
        // only fires on real documents.
        if let feed = Self.tolerantDict(from: unwrapped) {
            // The feed comes from the network but the engine applies every
            // `env` key process-wide, so the document is scrubbed first:
            // only the asset-directory keys survive, and inbounds must
            // already bind loopback. See `sanitizeFeedDocument`.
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

    /// Document `env` keys a subscription JSON feed may keep through the
    /// one-call start. The engine applies every document `env` key to the
    /// whole process, so a network feed must not smuggle process state:
    /// only the geo asset directory survives (the top-up above may have
    /// set it from the feed itself). Everything else, including any
    /// `xray.tun.fd` the feed ships, is dropped and reported.
    private static let feedEnvAllowList: Set<String> = [
        "xray.location.asset", "XRAY_LOCATION_ASSET",
    ]

    /// Scrubs a subscription JSON document before launch, returning the
    /// launchable text plus the dropped `env` keys for the log. Inbounds
    /// travel verbatim except the listen address: provider launches can
    /// only bind loopback, so an explicit off-loopback listen throws
    /// instead of launching a document the provider path cannot honor.
    /// TUN inbounds are exempt (the engine ignores their listen), and a
    /// missing listen passes through exactly as the manual path would
    /// launch it. Hand-built documents via `configuration(.json(...))`
    /// are the caller's own and are never scrubbed.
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

    /// Geo databases a launch will need, read from the once-decoded feed
    /// plus the typed options, without converting, transforming, or
    /// gating, so the remote start assembles exactly once. A JSON feed is
    /// scanned for `geosite:`/`geoip:` references in its routing and
    /// dns sections; a raw link feed converts to outbounds, which carry
    /// no references, so only the options matter there. References a
    /// `transform` would inject are not visible here: they are still
    /// caught by the launch-time gate, which refuses to run without
    /// them. Keep transforms out of the asset path, or pre-fetch
    /// those databases yourself.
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
        // Sorted: deterministic download order, deterministic logs.
        // The Set above would wander between runs otherwise.
        return names.compactMap(XrayGeoDatabase.init).sorted { $0.rawValue < $1.rawValue }
    }

    /// The database name in a string like `"geosite:category-ads"`.
    private static func databaseName(in text: String) -> String? {
        for database in ["geosite", "geoip"] where text.hasPrefix("\(database):") {
            return database
        }
        return nil
    }

    /// External data files a remote launch will need: the same scan as
    /// `referencedDatabases`, but for `ext:` filenames, which no
    /// downloader can fetch. The top-up checks them for existence
    /// instead of downloading them.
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

    /// Fail-fast geo database check over the final, post-transform
    /// document: what the routing and dns sections reference must exist
    /// wherever the engine will look for it. The document's `env` counts
    /// first, so an asset path shipped in it overrides the defaults.
    /// Same precedence as the engine's own lookup, which checks the
    /// document environment, then the process environment, before the
    /// fixed fallback directories.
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

    /// Guards every SOCKS inbound with the username + password. Other
    /// inbound types (HTTP, dokodemo-door, TUN) pass through untouched.
    /// A configuration with no SOCKS inbound is rejected as
    /// misconfiguration.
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

    /// Guards one SOCKS inbound object with a username + password. An
    /// inbound that already carries `users` or a `password` auth throws instead of
    /// being silently replaced: overwriting the document's own guard
    /// would lock out whoever those credentials belong to, and the
    /// caller must resolve the conflict deliberately. The assembly's own
    /// `auth: "noauth"` marker (written when the entry has no credentials
    /// of its own) counts as unguarded. Re-guarding with the identical
    /// pair is a no-op so re-applying options stays idempotent.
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
    /// untagged winner `"proxy"` in place so later stages agree on the
    /// name. Returns nil when the document has no outbounds, when the
    /// winner is not an object at all, or when nothing qualifies as a
    /// proxy: there is deliberately no fallback to the first outbound.
    /// A document of only passthrough outbounds (`freedom`,
    /// `blackhole`, `dns`, `loopback`) has no proxy, and resolving
    /// `.proxy` to `direct` would silently send tunnel traffic around
    /// the tunnel. The caller throws instead of aliasing.
    private static func ensureProxyTag(in config: inout XrayJSONObject) -> String? {
        guard case .array(var outbounds) = config["outbounds"], !outbounds.isEmpty else { return nil }
        let passthrough: Set<String> = ["freedom", "blackhole", "dns", "loopback"]
        // No `?? outbounds.startIndex` fallback here. See the doc
        // comment: an unqualified winner must fail, never alias.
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

    /// The first outbound's tag, if any.
    private static func firstOutboundTag(in config: XrayJSONObject) -> String? {
        guard case .array(let outbounds) = config["outbounds"],
              case .object(let first) = outbounds.first,
              case .string(let tag) = first["tag"] else { return nil }
        return tag
    }

    /// Appends the standard `direct` (freedom), `block` (blackhole), and
    /// `dns-out` (dns) outbounds when the routing rules reference
    /// them but the document does not define them. A `final`
    /// destination arrives as a trailing match-all rule, so it is
    /// covered by the same scan. No special case.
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

    /// Routes the `dokodemo-door` DNS-relay inbounds at an
    /// `inboundTag` → `dns-out` rule: without it the relay's queries
    /// fall through to `final` (or the proxy) instead of the local
    /// resolver. Appends one rule covering every relay tag no rule
    /// already claims, and creates the routing section when the document
    /// has none. A `dns` section is deliberately not required. The relay
    /// forwards to its own configured address either way, and the route
    /// is about the relay's traffic, not the section. Runs after the
    /// transform so transform-added relays are covered; runs before the
    /// standard-outbound backfill so a referenced `dns-out` always
    /// exists. An explicit route for a tag always wins over this
    /// default. Only unclaimed tags are appended.
    ///
    /// Only inbounds shaped like a DNS relay are routed: the remote
    /// `settings.port` or the local `port` must be 53 (either as a
    /// number or as text). The same inbound type doubles as a
    /// transparent redirect, and routing a port-80/443 redirect into
    /// `dns-out` would hijack non-DNS traffic. A fully-configured
    /// redirect to any other port is left alone. An inbound with no
    /// `settings` at all is treated as a relay: there is nothing to
    /// redirect with, so it can only be the DNS use. The `dns-out`
    /// created by the backfill is a bare protocol-plus-tag skeleton,
    /// and that is enough: the engine needs no `settings` on a dns
    /// outbound (verified: a document carrying exactly this skeleton
    /// launches).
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
            rules.append(.object([
                "type": .string("field"),
                "inboundTag": .array(uncovered.map(XrayJSONValue.string)),
                "outboundTag": .string("dns-out"),
            ]))
            routing["rules"] = .array(rules)
            config["routing"] = .object(routing)
        }
    }

    /// Port-53 evidence for the relay heuristic above, accepting the
    /// number and text spellings on both the local port and the remote
    /// `settings.port`.
    private static func looksLikeDNSRelay(_ entry: XrayJSONObject) -> Bool {
        let local: XrayJSONValue? = entry["port"]
        let remote: XrayJSONValue? = entry["settings"]?.objectValue?["port"]
        for value in [local, remote] {
            if value?.intValue == 53 { return true }
            if value?.stringValue == "53" { return true }
        }
        // No `settings` at all: nothing to redirect with, so the DNS
        // use is the only one left. A settings-carrying inbound
        // to any other port is a redirect, not a relay.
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

    /// The last lifecycle notes this session recorded, oldest first,
    /// capped at 200 entries: launches, byte counts, failures. A history
    /// of package-side actions, not engine output. For engine output, see `recentEngineLogs`.
    public func recentLogs(limit: Int = 200) -> [String] {
        stateLock.withLock { Array(_entries.suffix(max(0, limit))) }
    }

    /// Tails the engine's own log file named by the last launched
    /// document: the `access` / `error` paths in its log section. Paths
    /// are adopted only on a successful launch, so this tails the
    /// current run. A failed launch keeps the previous run's tail. The
    /// engine only writes when the document points it at files, so a
    /// `stdout`, `stderr`, `none`, or missing path throws `.invalidInput`
    /// naming the fix. Reads at most the trailing 256 KiB, so a verbose
    /// access log can't blow up the caller. The bridge exposes no log
    /// stream, so this is file tailing, the only engine output there is.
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
        // `none`, `stdout`, and `stderr` are streams, not files: nothing
        // to tail, so they record as missing and `recentEngineLogs`
        // throws the "point at a file" guidance instead of a read error.
        // Compared case-insensitively. The engine treats `STDERR` the
        // same as `stderr`, so the filter must too.
        guard let value, !value.isEmpty else { return nil }
        let lowered = value.lowercased()
        guard lowered != "none", lowered != "stdout", lowered != "stderr" else { return nil }
        return value
    }

    private func markLaunched() {
        stateLock.withLock { _connectedSince = Date() }
        usage.reset()
    }

    // Clears launch side effects on stop. The log file paths survive:
    // the files are still on disk, so `recentEngineLogs` keeps
    // tailing the last run until the next start overwrites them.
    private func markStopped() {
        stateLock.withLock {
            _connectedSince = nil
        }
    }
}

/// Username + password guarding the local entry points. Applied to every
/// SOCKS inbound in the assembled configuration (`auth: "password"`
/// with the pair in `users`); other inbound types are untouched.
public struct XrayCredentials: Sendable {
    public var username: String
    public var password: String

    internal init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

/// Traffic-sniffing settings injected into a configuration's inbounds
/// before launch. Applied per inbound: inbounds that already carry their
/// own `sniffing` object keep it, every other inbound receives this one.
public struct XraySniffing: Codable, Sendable {
    /// XrayDestination protocols to sniff (e.g. "http", "tls", "quic", "fakedns").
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

    /// Merges these settings into every inbound of a parsed configuration
    /// dictionary that does not already define `sniffing`.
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

// Value factories for session credentials, sniffing, and the full options
// bag. `start`/`build` still take `XraySessionOptions`; this only changes how one is
// made.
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
