# 07. Setting up the Network Extension (iOS TUN)

Proxy mode needs no system integration. TUN mode covers all-device
traffic and shows the VPN icon. It needs a Packet Tunnel Provider target,
and the engine must run inside it. The utun fd belongs to the provider
process and cannot cross processes.

## Step 1. The target

1. Xcode → File → New → Target → **Network Extension** → provider type
   **Packet Tunnel**. Name it e.g. `Tunnel`.
2. The template gives `PacketTunnelProvider.swift` (subclass of
   `NEPacketTunnelProvider`), an `.entitlements` file, and an Info.plist
   entry (`NSExtension` → `NSExtensionPointIdentifier` =
   `com.apple.networkextension.packet-tunnel`). Keep all three.
3. The provider is a separate process with its own sandbox: put shared
   state (selected server, stats) in an **App Group** container, and add
   the group to both the app and the provider targets.
4. Add this package to the provider target too. The engine runs there,
   so `import CoreXray` must resolve in both targets.

Memory budget: providers are jetsam-limited to 50 MiB for a packet
tunnel on current iOS. The Go runtime plus referenced `.dat` files fits,
but keep `geo` out of the provider unless routing needs it. Plain rules
need no geodata under gate semantics. Ship `.dat` files in the app. Copy
only referenced ones into the group container when `ensureAssets` says
the config needs them.

## Step 2. The provider start path

Order matters. Do settings first; the system needs routes
before traffic. Descriptor comes second, launch third, counters after.
Never write a read-packets loop. The engine owns the fd and reads it
itself.

```swift
import NetworkExtension
import CoreXray
import Foundation   // String(cString:), errno for the fd check below

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private var session = Xray.shared.newSession()
    private var monitor: XrayTrafficMonitor?
    private var watchdog: XrayTrafficWatchdog?

    override func startTunnel(options: [String: NSObject]?) async throws {
        // Read what the app stored in the group container: which server,
        // which routing, where geo lives.
        let plan = try TunnelPlan.load()   // your Codable in the group container

        // 1. Interface settings. Both families get the default route: an
        //    IPv4-only tunnel leaves IPv6 traffic outside it.
        let settings = NEPacketTunnelNetworkSettings(
            tunnelRemoteAddress: "127.0.0.1")
        let v4 = NEIPv4Settings(
            addresses: ["198.18.0.2"], subnetMasks: ["255.255.0.0"])
        v4.includedRoutes = [NEIPv4Route.default()]   // default route: all IPv4 apps
        settings.ipv4Settings = v4
        let v6 = NEIPv6Settings(addresses: ["fc00::2"], networkPrefixLengths: [7])
        v6.includedRoutes = [NEIPv6Route.default()]   // default route: all IPv6 apps
        settings.ipv6Settings = v6
        let dns = NEDNSSettings(servers: ["198.18.0.1"])
        dns.matchDomains = [""]            // tunnel-wide DNS: every lookup goes through the tunnel
        dns.matchDomainsNoSearch = true    // ...without appending search domains first
        settings.dnsSettings = dns
        try await setTunnelNetworkSettings(settings)

        // 2. The descriptor handoff. One guarded read off the packet flow.
        //    private key-value access is the only route (no public API
        //    exposes it); re-verify every iOS release. Throws .invalidInput
        //    instead of an Obj-C exception when a key renames. Callers that
        //    must avoid private API entirely can bridge packets instead:
        //    pump packetFlow.readPackets and writePackets through one end
        //    of a socketpair and hand the engine the other end.
        let fd = try Xray.shared.providerFileDescriptor(from: packetFlow)
        guard isUsablePacketTunnelFD(fd) else {
            throw TunnelError.misconfigured(["packet-tunnel descriptor failed validation"])
        }

        // 3. The document: prefer one the app assembled and stored in the
        //    group container. Conversion costs an engine round trip, and the
        //    provider has a time budget and a 50 MiB ceiling. Assemble here
        //    only when the plan carries a bare link instead of a document.
        let tun = try Xray.shared.tun(
            gateway: ["198.18.0.1/15"],       // documents the tunnel subnet; the engine does not use it for interface setup on iOS (NetworkExtension owns addresses and routes)
            autoSystemRoutingTable: ["0.0.0.0/0"],  // kept so autoOutboundsInterface stays "auto": Xray's own sockets bind outside the tunnel
            fileDescriptor: fd                // handed off; engine reads the fd itself
        )
        let config: XrayConfig
        if let prebuilt = plan.prebuiltConfig {
            config = try Xray.shared.configuration(.json(prebuilt))
        } else {
            var a = Xray.shared.assembler(.shareLinks(plan.serverLink))
            a.socks = nil
            a.dnsRelay = nil
            a.tun = tun
            a.routing = Xray.shared.routing(final: .proxy)
            a.log = Xray.shared.log(level: .warning, error: plan.errorLog.path)
            a.metricsPort = 24242
            config = try a.assemble()
        }

        // 4. Preflight as values: missing descriptor and non-loopback
        //    listens become checklist items, not crashes.
        let opts = Xray.shared.options(
            tun: tun,
            environment: ["xray.location.asset": plan.geoDir.path],
            metricsPort: 24242
        )
        let issues = try session.preflightIssues(.json(config.json), options: opts)
        guard issues.isEmpty else { throw TunnelError.misconfigured(issues) }

        // 5. Launch under a deadline. The provider has a time budget and
        //    the sync starts have no bound. They do not belong here.
        //    The deadline covers this call (including its internal build),
        //    not the assembly and preflight above: keep those off the
        //    hot path by preferring the prebuilt document in step 3.
        try await session.start(config, options: opts, deadline: 20)

        // 6. Counters and stall detection, after launch. Publish to the app
        //    via the group container + Darwin notify (poll from the app).
        monitor = try Xray.shared.trafficMonitor(port: 24242)
        watchdog = try Xray.shared.trafficWatchdog(
            port: 24242, interval: 10, stalledAfter: 60
        ) { [weak self] in try? self?.reconnect(plan: plan) }
        watchdog?.start()
    }

    override func stopTunnel(with reason: NEProviderStopReason) async {
        watchdog?.stop(); watchdog = nil
        monitor = nil
        // Stop does not wait for a launch still in flight, so a wedged
        // bridge hangs it the same way it hangs everything else. The
        // async form only avoids blocking this task while the stop waits
        // its turn on the lane; detect wedges with health(), recover with
        // a fresh provider process.
        try? await session.stopAsync()
    }
}

/// Optional descriptor hardening from step 2: open, read-write, and
/// naming a utun interface. (UTUN_OPT_IFNAME and SYSPROTO_CONTROL are
/// absent from the iOS Swift headers; values 2 and 2 come from Darwin's
/// net/if_utun.h and sys/sys_domain.h.)
private func isUsablePacketTunnelFD(_ fd: Int32) -> Bool {
    guard fcntl(fd, F_GETFD) != -1 || errno != EBADF else { return false }
    guard fcntl(fd, F_GETFL) & O_ACCMODE == O_RDWR else { return false }
    var name = [CChar](repeating: 0, count: 17)
    var len = socklen_t(name.count)
    guard getsockopt(fd, 2, 2, &name, &len) == 0 else { return false }  // SYSPROTO_CONTROL, UTUN_OPT_IFNAME
    return String(cString: name).hasPrefix("utun")
}
```

## Memory budget: the 50 MiB ceiling, and living in it

iOS kills provider processes that exceed their jetsam ceiling with no
warning and no callback. For a packet tunnel that ceiling is **50 MiB**
on current iOS. The Xray team states it in
[XTLS/Xray-core#4422](https://github.com/XTLS/Xray-core/issues/4422),
with app proxy and DNS proxy at 15, filter control/data at 50, app push
at 24. There is no API, Info.plist key, or
documented entitlement to raise it. On stock iOS the ceiling is
system-imposed and not negotiable. A kill looks like a random
disconnect. Limits are relaxed under the Xcode debugger, so you cannot
reproduce this attached. Diagnose it in `Settings → Privacy → Analytics
→ Analytics Data`: a `JetsamEvent` with reason `per-process-limit`
naming your provider is the fingerprint.

A 70 MB *setting* is the client's own guard, not the system
ceiling, and the engine still dies at 50 regardless of the UI.
(Streisand exposes its own memory-limitation toggle in
settings. That is app-level policy, not an entitlement.) The only published
method for raising the ceiling (Nov 2022) is a
**jailbreak** method. Anything else showing
high memory measures something else: the macOS provider (no such
ceiling), the containing **app** process instead of the provider, or a
debug build running relaxed.

What remains is footprint. Geo dominates it:

Referenced categories decide the cost, not files. The engine mmaps
a referenced `.dat` (upstream `XTLS/Xray-core#5480`, shipped in the core
we pin), so file size is not the bill. The unmarshalled rules are.
Scale from #4422: `geosite:ads` (749 rules) loads fine, while
`geosite:category-ads-all` (65,565 rules) and `geosite:cn` (94,767
rules) crash the tunnel. On iOS only
slimmed-down geofiles survive. A full Loyalsolider `geosite.dat`
(~21 MB on disk) leaves no room for the runtime once big categories
unmarshal. `ensureAssets` fetches only referenced databases, but you
choose which categories the config references. Prefer `geosite:ads`
over `category-ads-all`, split regions out of `cn`, and never
reference a giant category "just in case".

Download outside the provider. Fetching inside the extension burns
transient memory (TLS buffers, decode) against the same ceiling. The
app process has gigabytes. Do all networking there, write finished
`.dat` files to the group container, and let the provider only map and
read them.

The engine caps itself on iOS and tvOS: libXray pins the heap around
30 MiB with aggressive GC at the first `runXray`, and
`setenv("GOMEMLIMIT=...")` does not move it. Go heap plus unmarshalled
geo plus provider overhead must stay under 50. The same cap does not
cover the calls before the first launch (`ping`, `validate`, geo
inventory): keep those off the provider, or at least off giant
databases. Upstream suggests leaving ~20 MiB for the running proxy on
top of startup peak. Sample `os_proc_available_memory()` next to traffic
snapshots in beta builds: it reports what jetsam allows right now, and
a drop that correlates with near-zero headroom is a memory kill, not a
network failure. The fix is footprint, not reconnect logic. It will not
stop a leak.

Keep logging out of memory. Use a file sink with a serial queue (05).
Never accumulate lines in the provider. The 200-line ring buffer is the
only in-memory log, and it is bounded.

If memory pressure forces a choice, drop `geosite` first: inline the
handful of domains you actually route as plain strings (zero bytes) and
keep only `geoip` rules. Category blocking (`geosite:ads`) has no
zero-byte substitute. That is the file you budget for.

## Geo routing in the provider

Geo routing needs rules referencing `geosite:`/`geoip:`, the `.dat`
files resolving them, and `xray.location.asset` pointing at the files.
Stages split across processes:

```swift
// APP PROCESS, at subscription refresh. Gigabytes available, no rush.
// ensureAssets scans the assembled config for geosite:/geoip: references
// (routing rules AND dns hosts keys) and fetches ONLY the referenced
// databases into the group container. Unreferenced configs download
// nothing. That is the whole memory strategy.
let dir = try await Xray.shared.ensureAssets(
    for: config,                                   // scan this document
    in: groupContainer.appendingPathComponent("geo")
)
```

```swift
// PROVIDER, at launch. Point, don't fetch. The document's env map is
// applied into the engine's process at start, so this one key wires the
// whole lookup chain: engine → env → .dat files.
let opts = Xray.shared.options(
    tun: a.tun,
    environment: ["xray.location.asset": dir.path],
    metricsPort: 24242
)
try await session.start(config, options: opts, deadline: 20)
```

Four rules that make it correct:

1. Sniffing is required in TUN mode. Packets arrive as raw IPs, while
   `geosite:` matches *domains*. Without SNI sniffing the engine never
   learns the domain and geosite rules match nothing. Always
   set `a.sniffing = Xray.shared.sniffing()` (or inherit it per-entry)
   when any domain/geosite rule exists. Proxy mode gets this from the
   inbound handshake. TUN mode does not.
2. `domainStrategy` decides how strictly domains match. `.asIs` matches
   only what sniffing/DNS recovered. `.ipIfNonMatch` falls back to IP
   (geoip) rules when no domain is known. Set it explicitly on
   `routing()`: a nil strategy omits the key and the engine falls back
   to its own default, which may not suit a tunnel.
3. Stage files instead of bundling them. Ship no `.dat` in the
   provider. Copy only referenced ones into the group container. A
   config update that drops the last `geosite:` rule deletes the
   file. Stale files keep consuming memory.
4. Missing files fail fast. If the provider launches a
   geo-referencing config with no files at the env path, `build` throws
   `.geoAssets` naming the file. Tell the user to open the
   main app (which re-runs `ensureAssets`) instead of retrying a launch
   that cannot succeed.

## Step 3. The app side

Install the tunnel, then start and stop it. Point the manager at an
explicit protocol object and leave `enforceRoutes` off: with it on,
tunnel rules take precedence over local routes and the provider's own
outbound traffic can loop back into the tunnel (connected, no
traffic). Do not combine it with `includeAllNetworks` without
understanding that precedence.

```swift
// Install once (Settings → VPN prompts the user), then start/stop:
let manager = NETunnelProviderManager()
try await manager.loadFromPreferences()
let proto = NETunnelProviderProtocol()
proto.providerBundleIdentifier = "com.yourapp.Tunnel"
proto.serverAddress = "VPN"   // cosmetic
proto.enforceRoutes = false   // the default; see above
manager.protocolConfiguration = proto
manager.isEnabled = true
try await manager.saveToPreferences()
try manager.connection.startVPNTunnel()

// Stats path: provider writes TunnelStats (up/down/speeds/uptime, see 03)
// to the group container and posts a Darwin notification; the app reads
// on wake. Never poll the metrics port from the app. It lives in the
// provider process on its loopback.
```

`setTunnelNetworkSettings` before launch, `deadline:` on every start,
`preflightIssues` before every launch, `watchdog` after every launch.
Reconnect logic is in `09-stay-connected.md`. Repeated in-process
rebuilds accumulate the engine's global dialer state: after many
reconnects without a process restart, watch headroom the same way as
for leaks, and bounce the tunnel for a fresh process if it slides.
