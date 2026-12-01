# CoreXray-Swift

libXray as a Swift Package: `Package.swift` points at the
`libxray-apple-cgo.zip` asset of each [XTLS/libXray release](https://github.com/XTLS/libXray/releases),
with a typed Swift API over the C bridge in `LibXray.xcframework`.

libXray embeds Xray-core in iOS, macOS, and
tvOS clients. Two layers:

- A binary target whose URL and SHA-256 checksum name one XTLS release,
  moved forward by maintainer-merged core-update PRs. SwiftPM downloads the zip per version, verifies
  the hash, unpacks `LibXray.xcframework`, and caches it. This repository
  stores no binaries.
- `CoreXray`, a Swift module over the engine's single JSON entry point.
  `XrayAssembly` turns intent into a launchable document, `XraySession`
  owns launch lifecycles, `XrayConfig` is the configuration value, and
  `Xray` answers one-shot questions.

Maintainers: versioning, the core-update flow, and the repo layout are in [`CONTRIBUTING.md`](CONTRIBUTING.md).

- [Requirements](#requirements)
- [Installation](#installation)
- [Importing](#importing)
- [The engine in ninety seconds](#the-engine-in-ninety-seconds)
- [Concepts](#concepts)
- [API reference](#api-reference)
  - [`XrayAssembly`: one value in, one document out](#xrayassembly-one-value-in-one-document-out)
  - [`XrayConfig`: the document as a value](#xrayconfig-the-document-as-a-value)
  - [`XraySession`: build, tweak, then launch](#xraysession-build-tweak-then-launch)
  - [`XrayRouting`: where traffic goes](#xrayrouting-where-traffic-goes)
  - [`XrayDNS`, `XrayFakeDNS`, `XrayLog`: verbatim sections](#xraydns-xrayfakedns-xraylog-verbatim-sections)
  - [Proxy mode vs TUN mode](#proxy-mode-vs-tun-mode)
  - [One-shot questions on `Xray`](#one-shot-questions-on-xray)
  - [Value factories on `Xray.shared`](#value-factories-on-xrayshared)
  - [`Xray.shared.ping`: latency through the real path](#xraysharedping-latency-through-the-real-path)
  - [`XrayTrafficMonitor`: live speed and totals](#xraytrafficmonitor-live-speed-and-totals)
  - [Geo databases](#geo-databases)
  - [Subscriptions: fetch, unwrap, parse](#subscriptions-fetch-unwrap-parse)
  - [`XrayError`: five cases](#xrayerror-five-cases)
  - [The typed tree: `XrayJSONValue`](#the-typed-tree-xrayjsonvalue)
  - [Raw bridge](#raw-bridge)
- [Choosing a server: ping, then connect](#choosing-a-server-ping-then-connect)
- [iOS tunnel provider: the whole start path](#ios-tunnel-provider-the-whole-start-path)
- [Testing your app: mock the session](#testing-your-app-mock-the-session)
- [Troubleshooting](#troubleshooting)
- [Staying connected: the rebuild recipe](#staying-connected-the-rebuild-recipe)
- [Credits](#credits)
- [Examples: step-by-step guides](#examples-step-by-step-guides)

## Requirements

macOS 13+, iOS 15+, tvOS 17+, Swift 5.9 / Xcode 15+. The framework includes no
watchOS or visionOS slices because XTLS does not build them. The framework is static, so linking
requires the `Security` framework (`Security.framework`) and `libresolv`; the package links both through its
own target settings. On the first
resolve of a version SwiftPM fetches the ~100 MB zip from XTLS, checks the
checksum, and unpacks it; later builds on the same machine reuse the cached
framework.

## Installation

Xcode: File > Add Package Dependencies, and enter

```
https://github.com/amirsaam/CoreXray-Swift.git
```

In `Package.swift`:

```swift
.package(
    url: "https://github.com/amirsaam/CoreXray-Swift.git",
    .upToNextMinor(from: "261109.1.1")
)
```

Pick Up To Next Minor Version in Xcode's requirement dropdown (or write
`.upToNextMinor` as above). Versions are `Epoch.Major.Minor`:

- Epoch is the XTLS/libXray release the framework came from, dots
  removed: upstream `v26.10.31` is epoch `261031` (each group padded to two
  digits, so `26.9.5` is `260905` and epochs stay chronologically
  sortable).
- Major is the package major: a breaking Swift API reshape.
- Minor is the package minor: additions and fixes.

`261109.1.1` is core 26.11.9 with Swift code 1.1. The trailing pair
fingerprints the Swift code only: if the core moves but the Swift
layer is untouched, the numbers carry over, so a core bump with an
unchanged Swift layer keeps the `1.1` tail. A Swift change on the
same core bumps the tail.

`.upToNextMinor(from: "261109.1.1")` allows `>=261109.1.1, <261109.2.0`, so
Swift fixes on the same core arrive on the next resolve, while a Swift major
(`261109.2.0`) or a new core epoch never applies automatically. `.exact`
pins the version.

Each version downloads once (~100 MB): SwiftPM fetches the zip
from XTLS, checks the checksum, and unpacks it; later builds reuse the
cached framework. Resolving `261109.1.1` embeds the engine
that tag's `Package.swift` names. No binaries are committed here.

Tags under the previous date-based scheme (`26.10.31`, `v26.10.31`) were
removed and no longer resolve. Use a current `Epoch.Major.Minor`
version.

## Importing

```swift
import CoreXray
```

The import exposes the `Xray` namespace, `XraySession`,
`XrayConfig`, and the support types. `Xray.shared.sendRawRequest(_:)` sends a raw JSON document to
the engine through the same serial lane as every other call.

## The engine in ninety seconds

Xray-core runs in-process. It takes a complete JSON configuration,
launches listeners and outbounds inside the app, and runs until
stopped or replaced. Subscription texts and share links convert to that JSON; validating configs, probing
servers, and picking free ports build on top. The engine keeps no readable session history; the app owns the lifecycle.

```swift
import CoreXray

// 1. Hold a session for as long as its engine should live
let session = Xray.shared.newSession { print("[xray]", $0) }

// 2. Describe what you want; get a working document back
let config = try Xray.shared.proxyConfiguration(
    .shareLinks(pastedText),
    routing: Xray.shared.routing(
        rules: [Xray.shared.routingRule(domains: ["malware.example.com"],
                                        destination: .block)],
        final: .proxy
    ),
    log: Xray.shared.log(level: .warning)
)

// 3. Launch it, and stop it later
try session.start(config)
try session.stop()
```

## Concepts

Six facts explain nearly every behavior below.

1. **The engine is process-global and singular.** Xray-core runs in-process
   with one instance per process: one running configuration at
   a time. `launch`
   replaces, `stop` clears, `isRunning` reports the engine's state.
   The app holds the lifecycle through one `XraySession`.
2. **The bridge is one serial lane.** Every call crosses a single serialized
   transport into the Go runtime. Calls never interleave. Concurrent `start`/`stop` from two threads is a logic race this package
   does not referee: keep each session on one serial context. A wedged engine call cannot be cancelled from Swift. Bounds
   (`deadline:`, `health()`'s ~5s idle cap, longer only while the lane is
   legitimately busy) abandon the wait, never the call.
3. **Configuration is a JSON document; the package builds it from typed values.**
   The engine accepts a complete JSON config. Factories, assemblies, and options build that document without
   writing JSON, and `transform`/`patch` cover the keys the
   typed values do not. `build()` returns the document; `config.json` holds it for inspection.
4. **Environment travels in the document.** The engine applies the
   document's `env` map into its own process environment at launch. It carries `xray.location.asset` (geo directory),
   `xray.tun.fd` (TUN descriptor), and similar engine settings. Launching a descriptor-less TUN document clears stale `xray.tun.fd`
   from the process and writes an explicitly empty value into the launched document's `env`, which overwrites
   the copy the engine cached: the engine never unsets what a previous launch set.
5. **Geo data is lazy and external.** The engine resolves `geosite:` /
   `geoip:` at traffic time from `.dat` files found via `env` and
   reports no error for missing files until then. Missing files cause dead routing with no error to catch:
   references are checked at build, databases are fetched by `ensureAssets`,
   and plain
   domains/IPs require no database.
6. **16 MiB is the engine's ceiling.** Requests over 16 MiB are rejected
   before crossing the bridge: feeds, raw requests, and all other calls. A
   well-formed giant request fails as it would remotely, without
   the round trip.

## API reference

After `import CoreXray`, values are built through
factories on `Xray.shared`. Value inits are internal; user code passes
values to functions. Blocking
calls require a
background task from UI code (or use the async variants). Failures arrive as
`XrayError` with five cases (`.engineFailed`, `.bridgeFailed`,
`.invalidInput`, `.geoAssets`, `.timedOut`).

### `XrayAssembly`: one value in, one document out

`XrayAssembly` describes intent (proxy source, entries, traffic)
and `assemble()` returns a launchable `XrayConfig`. Every field is optional except `source`:

```swift
// One call, no structs: conversion plus entries and sections.
try Xray.shared.proxyConfiguration(
    .shareLinks(text),   // or .outboundJson(singleOutbound); full docs go to configuration(.json)
    remarks: "main",     // label stored in the document; nil omits it
    socksPort: 10808,    // socks entry on 127.0.0.1; nil drops it
    httpPort: nil,       // set to add an HTTP entry on 127.0.0.1
    dnsRelay: true,      // local DNS door on 127.0.0.1; false drops it
    routing: nil,        // the routing section; nil leaves conversion output alone
    dns: nil,            // verbatim dns section; nil leaves it out
    log: nil,            // verbatim log section; nil leaves it out
    credentials: nil,    // guards the SOCKS entry; nil leaves it open
    environment: nil,    // merged into the document's env
    geoCheck: true       // fail when referenced geo files are missing
)

// Full control: tune the assembly, then assemble it.
var assembly = Xray.shared.assembler(.shareLinks(text))
assembly.socks = try Xray.shared.socksEntry(port: 10880)
assembly.routing = Xray.shared.routing(rules: [...])
assembly.metricsPort = 24242          // adds XrayMetrics listener + stats + policy
assembly.observatory = try Xray.shared.observatory(subjectSelector: ["proxy"])
assembly.environment = ["xray.location.asset": dir]  // merged into the document's env
assembly.credentials = Xray.shared.credentials(username: "u", password: "p")  // guards the SOCKS entry
assembly.geoCheck = true  // fail assemble() when referenced geo files are missing (default)
assembly.tun = try Xray.shared.tun(name: "utun7", fileDescriptor: fd)
assembly.patch = { $0["log"] = ["loglevel": "warning"] }  // sees the final document: overrules everything above
let config = try assembly.assemble()
```

Assembly order: `source` converts (share links become outbounds;
a single outbound object is wrapped as the outbounds; the first outbound
is the `.proxy` destination), verbatim
sections (`dns`, `fakeDNS`, `log`, `routing`, `observatory` when set, metrics
when `metricsPort` is set, `env` merged from `environment`, SOCKS guards
from `credentials` when set) are written, the
tun inbound replaces any same-tag tun inbound when `tun` is set (with `xray.tun.fd` merged into
`env` when it carries a descriptor), entries are upserted by tag, standards
(`.direct` / `.block` /
`.dns`) are appended when routing references them but the document lacks them,
and `patch` runs last. Then the geo asset check runs (see
[Geo databases](#geo-databases)): routing or dns references like
`geosite:category-ads` fail assembly with `.geoAssets` when the database is
missing or unreadable.

Three guarantees hold for every assembly:

- The source is a server description, never a finished document.
  `.shareLinks` converts links into outbounds; `.outboundJson` wraps one
  outbound object as the outbounds. A full document has no case here.
  It goes through `Xray.shared.configuration(.json(...))` or
  straight to a session.
- The assembled document keeps the converted proxy tag (typically the link's
  `#fragment`), appends what it derived, and never deletes what
  conversion produced. A whole `outbounds` key in `patch` would lose the server. Do not put one there.
- Destinations are logical, not tags: `.proxy` resolves to the converted
  outbound's real tag (assigned `"proxy"` if it had none), `.direct` /
  `.block` / `.dns` (which routes to the engine's own `dns-out` outbound)
  resolve to standard outbounds added automatically when
  referenced but missing, and `.custom("tag")` passes a tag through verbatim
  for caller-provided outbounds. Sending traffic to `.proxy` when the
  document has no outbounds is an `.invalidInput` error.

`socks` (default `127.0.0.1:10808`, tagged `socks-in`),
`http` (default nil: `127.0.0.1:10809`, tagged `http-in`), and `dnsRelay`
(default: a `dokodemo-door` on `127.0.0.1:10810` relaying to `1.1.1.1:53`
over UDP, feeding the `dns-out` outbound) open the local entry points; set
any to nil to drop it. Proxy mode is entries on the loopback interface; TUN
mode sets `tun` to an `XrayTunEntry`, which upserts a `tun`
inbound (tagged `"tunIn"` by default) for device-wide capture. Both can
coexist. Each entry carries its own `auth` (`XrayCredentials`, nil means
open); `XraySessionOptions.credentials` guards every SOCKS inbound at once and leaves the tun inbound
alone (tun takes no auth: packets, not connections).

Entry details:

- `socksEntry(tag:listen:port:udp:auth:sniffing)`. Defaults
  `"socks-in"`, `"127.0.0.1"`, `10808`, `true`, nil, and nil sniffing (the
  entry inherits the assembly's through the pipeline; an explicit
  value overrides it). Open entries write `auth: "noauth"`; guarded
  ones write `auth: "password"` with the pair in `users`.
- `httpEntry(tag:listen:port:auth:sniffing)`. Defaults `"http-in"`,
  `"127.0.0.1"`, `10809`, nil, and nil sniffing (same inheritance as the
  SOCKS entry). Open entries omit
  `settings`; guarded ones write the pair in `accounts` (the
  HTTP inbound has no `auth` field in the engine schema).
- `dnsRelay(tag:listen:port:address:remotePort:network:)`. Defaults
  `"dns-in"`, `"127.0.0.1"`, `10810`, `"1.1.1.1"`, `53`, `"udp"`. It has no
  sniffing of its own; the assembly's `sniffing` covers it like any inbound
  without settings.

### `XrayConfig`: the document as a value

```swift
public struct XrayConfig {   // inits are internal; build one via Xray.shared.configuration
    public var json: String
    public func shareLinks() throws -> String
    public func validate() throws
    public func validateOffline() throws
}
public enum XrayConfigSource { case json(String); case shareLinks(String) }
public enum XrayAssemblySource { case shareLinks(String); case outboundJson(String) }
```

`XrayConfigSource` is what a session starts from: full JSON text or share
links. `XrayAssemblySource` is what an assembly builds from: share links or
one outbound object, never a full document, which goes through
`configuration(.json(...))` instead. `decodeSubscription` and
`generateAgeKeyPair` are on `Xray.shared`.

- `configuration(.json(_))` stores text untouched without validation; validation is
  `validate()`'s job.
- `configuration(.shareLinks(_):ageSecret:)` accepts `vless://`,
  `trojan://`, `ss://`, `socks://`, and `hysteria2://` links, one link,
  newline-separated mixed feeds, or a base64 blob of those.
  `vmess://`, `wireguard://`,
  and `{"outbounds":[...]}` JSON blobs are dropped by its converter, so a
  feed of only those throws `XrayError` ("no valid outbound found").
  Entries the engine cannot build are dropped; if nothing survives, it throws. When the feed exports Age-encrypted
  content, pass the `AGE-SECRET-KEY-...` string as `ageSecret`.
- `shareLinks()` returns one routable outbound per share link,
  newline-separated. A document with no routable outbounds yields an empty
  string.
- `validate()` checks a configuration without starting anything, and runs
  the same geo-asset gate the launch path runs: a `geosite:`/`geoip:`/`ext:`
  reference whose file is missing or unreadable fails here. The thrown error carries the engine's parser complaint or the gate's
  `.geoAssets` report. It needs the engine stopped. While running, use
  `validateOffline()`, which checks shape (entry arrays, tag/protocol
  presence, no `reverse` section) without touching the engine. Unknown
  top-level sections are ignored, as the engine ignores them.
- `decodeSubscription` (on `Xray.shared`) unwraps a provider's Age-encrypted
  subscription export: text starting with the Age armor header is decrypted
  with `ageSecret`, and any other text comes back unchanged. It does not
  parse links and does not base64-decode. A link list or a base64 blob goes
  to `configuration(.shareLinks:ageSecret:)`, which handles both.

`json` is plain text for persistence, logging, or editing between calls. For
share-link input the engine keeps only projected, buildable
outbounds, so the result is pruned to what this build can run.

### `XraySession`: build, tweak, then launch

`XraySession` owns the launch
lifecycle with an optional log sink, and its `build` is the low-level path
underneath assemblies: same pipeline, knob by knob, with `transform` running
last. One session per engine. Starting again replaces the running
instance.

Concurrency: `XraySession` is `@unchecked Sendable`, safe to hold across `Task`
boundaries, with internal state behind a lock and bridge calls serialized on
the transport lane. Keep each session on one serial context:
`logger` runs on the caller's thread, and interleaving two sessions'
start/stop sequences is a logic race no lock referees. `XrayAssembly` is
not `Sendable`: its `patch` closure runs exactly once on the
assembling thread. Marking it `Sendable` would force `@Sendable` on user code.

```swift
let session = Xray.shared.newSession { print("[xray]", $0) }
let config = try Xray.shared.configuration(.shareLinks(pastedText))
try Xray.shared.validate(.shareLinks(pastedText))
let assembly = Xray.shared.assembler(.shareLinks(pastedText))

// One call, no structs: converted document with a socks inbound on 10808.
let proxy = try Xray.shared.proxyConfiguration(
    .shareLinks(pastedText),
    socksPort: 10880,
    routing: Xray.shared.routing(rules: [Xray.shared.routingRule(domains: ["geosite:category-ads-all"], destination: .block)])
)
try session.start(proxy)
```

```swift
let session = Xray.shared.newSession { print("[xray]", $0) }

// Inspect before committing: builds JSON, applies the pipeline, starts nothing.
let config = try session.build(
    .shareLinks(pastedText),
    options: Xray.shared.options(
        sniffing: Xray.shared.sniffing(),
        transform: { $0["log"] = ["loglevel": "warning"] }
    )
)

// Launch from a source, an assembled config, raw JSON you control end to
// end, or a config file on disk.
try session.start(.json(savedJSON))
try session.start(config)
try session.start(rawJSON: savedJSON)
try session.start(contentsOf: configFileURL)

// Async variants free the caller while the engine blocks.
try await session.start(.shareLinks(pastedText))
try await session.validate(.json(savedJSON))

// Deadline variant for providers: the system kills a start that overstays
// its time budget, so give up first. A timed-out start stops what it began
// (stop-if-current: a newer launch is never killed) before throwing
// `.timedOut`, which the provider can catch and retry. If the engine never
// answers at all the throw still arrives on time, and the orphan self-stops
// when (if) it ever finishes. Providers must use this (or the plain async
// variant): the sync starts cannot be bounded.
try await session.start(.shareLinks(pastedText), deadline: 20)

// One call for the whole provider start: fetch, unwrap, top up geo assets,
// launch under a deadline. The feed is fetched fresh every call. Nothing
// cached, nothing auto-refreshed. Feeds are capped at the engine's own
// 16 MiB request limit (`timeoutSeconds`, 30 by default, bounds the wait);
// anything past the cap throws before decoding. assetDirectory becomes
// xray.location.asset unless the options already set it.
try await session.start(
    remoteSubscription: feedURL,
    assetDirectory: dataDir,
    options: Xray.shared.options(tun: tun, metricsPort: verifiedPort)
)

// Provider sanity before launch: loopback-only inbounds with an explicit
// listen address, plus a tun inbound that carries its file descriptor.
try session.preflightForProvider(.shareLinks(pastedText), options: opts)

// Same check as values, for UI: [] means provider-ready, anything else
// renders next to its fix instead of parsing an error string.
let issues = try session.preflightIssues(.shareLinks(pastedText), options: opts)

try session.stop()
try session.isRunning() -> Bool
```

`XrayConfigSource` is `.json(String)` or `.shareLinks(String)`; share links
convert through the engine first, then the pipeline applies in order: environment, tun, observatory, sniffing, dns, `fakedns`, log,
metrics, routing, a `dns-in → dns-out` route when a `dokodemo-door` relay
inbound meets a `dns` section, credentials, then `transform` last, then the
standard outbounds, then the geo asset check.

`XraySessionOptions` fields and defaults: `sniffing` (nil), `transform` (nil),
`routing` (nil, replaces any routing section already in the document),
`credentials` (nil, when set, guards every SOCKS inbound and rejects a
document with none as misconfiguration; the tun inbound is untouched),
`tun` (nil, set to an `XrayTunEntry` for device-wide capture),
`environment` (nil, entries merged into the document's `env`, which
the engine applies as its own process environment at launch; keys already in the document win),
`observatory` (nil, see `XrayObservatory` under traffic. Setting it
without `metricsPort` throws `.invalidInput` at build; probe
answers are published on the metrics endpoint),
`geoCheck` (true, refuses a document whose routing or dns
references `geosite:` / `geoip:` categories with no readable
database), `dns` (nil, replaces any dns section), `fakeDNS` (nil,
replaces any fakedns section), `log` (nil, replaces any log section).

Notes on the pieces:

- `XraySniffing` merges a `sniffing` object into every inbound that does not
  already define one. Fields: `destOverride` (default
  `["http", "tls", "quic", "fakedns"]`), `enabled` (default true),
  `routeOnly` (default false), `domainsExcluded` (default empty),
  `metadataOnly` (default false). Inbounds with their own settings keep
  them. (`probeURL` and `enableConcurrency` are `XrayObservatory` fields.)
- `transform` mutates the parsed configuration in place and (like
  `assembly.patch`, which holds the same last position) overrules
  everything, including sniffing and routing. It works on a typed
  tree (`XrayJSONObject`, values are `XrayJSONValue`): literals build documents, subscripts and dynamic members read them.
  ```swift
  var doc: XrayJSONValue = ["log": ["loglevel": "warning"]]
  doc["log"]?["loglevel"] = "error"
  doc.log?.loglevel?.stringValue // "error"
  ```
- `logger` receives lifecycle notes (launch events, byte counts of the final
  JSON). Set it at init or any time after. Every note is also stored in the
  `recentLogs()` ring buffer (last 200, oldest first).
- `connectedSince` records when the running instance came up (nil before the
  first start, nil after every stop). Traffic totals
  reset on every launch.
- `recentEngineLogs(_ kind: XrayEngineLogKind, lines:)` tails the engine's own
  log file (`.access` / `.error`) named by the last launched document's log
  section. Paths are adopted only on a successful launch. The engine must be pointed
  at files first
  (`log(access: path, error: path)`); anything else throws `.invalidInput`.
  At most the trailing 256 KiB are read.
- `XraySessionProviding` is the session's protocol for test mocks; `newSession()` returns the real
  thing.

`Xray.shared.launch(_:)` / `Xray.shared.stop()` are the lower-level calls the session
delegates to. Prefer the session.

### `XrayRouting`: where traffic goes

Rule order and strategy apply as declared. Any routing section already in the document is replaced;
`transform` merges with existing rules.

```swift
Xray.shared.routing(
    domainStrategy: .ipIfNonMatch,  // or .asIs / .ipOnDemand; nil omits it (XrayRoutingDomainStrategy)
    rules: [
        Xray.shared.routingRule(domains: ["geosite:ads", "full:tracker.example.com"],
                                destination: .proxy),
        Xray.shared.routingRule(ips: ["geoip:private", "192.168.0.0/16"],
                                destination: .direct),
        Xray.shared.routingRule(inboundTags: ["dns-in"], destination: .dns),
    ],
    final: .proxy  // catches whatever no rule matched; nil omits it.
    // The engine has no `final` field, so it is written as a trailing
    // `network: "tcp,udp"` rule. Every connection the engine routes is
    // TCP or UDP. (A truly condition-less rule is rejected by the engine
    // as having no effective fields, hence the network condition.)
)
```

`XrayRoutingRule` fields (all default to empty/nil; only what is set is written):
`domains` (plain `example.com`, `full:`, `domain:`, `regexp:`, `geosite:`),
`ips` (CIDR, `geoip:`), `port` (`"443"`, `"80,443"`), `network` (`"tcp"`,
`"udp"`), `protocols` (sniffed: `http`, `tls`, `bittorrent`),
`inboundTags`, and `destination`. Fields within a rule combine with AND,
rules combine with OR. Every rule requires a destination; rules without
one write no `outboundTag`. A rule with neither
conditions nor a destination is rejected at build (`.invalidInput`).

`geosite:` / `geoip:` categories need the corresponding `.dat` files where
the engine looks for assets, and the assembly enforces that before
launch (see [Geo databases](#geo-databases)). Only a plain
domain or IP list converted to a database lookup requires
them; everything else routes without a database.

### `XrayDNS`, `XrayFakeDNS`, `XrayLog`: verbatim sections

`dns`, `fakeDNS`, and `log` are verbatim like `routing`: what is declared is
written, replacing anything already in the document. Empty collections and
nil fields are omitted from the wire.

```swift
Xray.shared.dns(
    hosts: ["geosite:malware": "127.0.0.1"],  // default empty
    queryStrategy: .useIPv4,                  // or .useIP / .useIPv6; nil omits it (XrayDNSQueryStrategy)
    servers: [                                // default empty
        .detailed(address: "fakedns", domains: ["geosite:category-ir"]),
        .plain("https://dns.google/dns-query"),
    ]
)
Xray.shared.fakeDNS(ipPool: "198.18.0.0/16", poolSize: 512)  // throws on poolSize < 1; one array entry, both required
Xray.shared.log(
    level: .warning,     // or .debug / .info / .error / .none; nil omits it
    access: "/path/access.log",  // nil omits it
    error: "/path/error.log",    // nil omits it
    dnsLog: true                 // nil omits it
)
```

Servers take both engine forms: a bare address (`.plain`) or an address
scoped to domains (`.detailed`).

### Proxy mode vs TUN mode

Proxy mode moves one app's traffic: the engine opens ports on the device
and traffic sent there goes through. On macOS a system proxy
setting covers the whole machine; on iOS it covers the app's own requests.
Other apps are untouched, with no entitlements.

TUN mode is device-wide capture through the engine's `tun` inbound.
A `protocol: tun` document passes `validate()` and launches
with a handed-off descriptor. The
engine reads packets off a TUN interface; interface ownership
decides the setup:

- On macOS, the engine creates the interface itself from the entry's `name`
  (e.g. `"utun10"`). No descriptor is needed. Route traffic at it via
  `autoSystemRoutingTable` (e.g. `["0.0.0.0/0", "::/0"]`). Creating a utun unprivileged fails with "operation not permitted"; the
  engine-running process needs VPN privileges for this path.
- On iOS, the interface belongs to the NetworkExtension, so the provider
  reads its file descriptor and hands it over through
  `XrayTunEntry(fileDescriptor:)`. The kit merges it into the document's `env`
  as `xray.tun.fd`, the variable Xray-core reads from its own environment
  at launch. Nil descriptor, like nil entry, writes no `env` key: proxy-mode
  documents never carry tunnel state. The read is one call:
  `providerFileDescriptor(from: packetFlow)` takes the provider's flow (as a
  plain `NSObject`, no import needed) and returns the descriptor, throwing
  `.invalidInput` when the key path is absent or the value unusable. No
  public API exists for this value; the helper uses private key-value
  access. Re-verify it every iOS release and keep
  it isolated to this call.

`XrayTunEntry` fields, all defaulted: `tag` (`"tunIn"`), `listen`
(`"127.0.0.1"`), `name` (nil, the engine's default), `mtu` (1500),
`gateway` (nil, e.g. `["198.18.0.1/15", "fc00::1/64"]`; IPv4 only on
macOS), `dns` (nil, XrayDNS servers the engine puts on the interface), `userLevel` (nil, level 0),
`autoSystemRoutingTable` (nil, e.g. `["0.0.0.0/0", "::/0"]`),
`autoOutboundsInterface` (nil, but the wire says `"auto"` when a routing
table is set without an explicit interface, mirroring the engine's
default from `TunConfig.Build`. With no table the key stays absent;
forcing `"auto"` there breaks descriptor hand-off),
`fileDescriptor` (nil), and `sniffing` (nil, inheriting the session's through
the pipeline like any entry default). The entry carries no
port and no auth. Traffic arrives as packets, not connections; keep
any SOCKS listener on localhost and guarded when both modes coexist.

The engine applies the document's
`env` entries into its own process at launch and never unsets them, so a
descriptor from an earlier tunnel session would persist into the next fd-less
launch. Assembling with a descriptor-less `XrayTunEntry` clears
`xray.tun.fd` (both spellings) from the process environment.

Outside this package, the provider sets tunnel network settings
with default routes and XrayDNS pointing at the utun interface, reads the
interface file descriptor, then assembles with the descriptor and launches in the provider process. The engine runs where the interface lives
(the extension on iOS, the app on macOS):

```swift
let tun = try Xray.shared.tun(
    gateway: ["198.18.0.1/15"],
    autoSystemRoutingTable: ["0.0.0.0/0"],
    autoOutboundsInterface: "auto",
    fileDescriptor: fd   // from the provider's utun interface; omit on macOS
)
try Xray.shared.newSession().start(
    .shareLinks(serverFeed),
    options: Xray.shared.options(tun: tun)
)
```

`validate` checks the tun document; `build` returns the exact document the provider runs.
Installing the tunnel requires a user-approved VPN configuration
(Settings → General → VPN). Proxy mode requires no configuration and stops
with the app process.

### One-shot questions on `Xray`

```swift
Xray.shared.version() throws -> String
Xray.shared.isRunning() throws -> Bool
Xray.shared.health() throws -> Bool
Xray.shared.findAvailablePorts(count: Int = 1, excluding: [Int] = []) throws -> [Int]
Xray.shared.verifyAvailablePorts(count: Int = 1, excluding: [Int] = []) throws -> [Int]
Xray.shared.ping(_ targets: [XrayPingTarget], options: XrayPingOptions? = nil) throws -> [XrayPingResult]
Xray.shared.decodeSubscription(_ text: String, ageSecret: String? = nil) throws -> String
Xray.shared.generateAgeKeyPair(kind: .x25519) throws -> XrayAgeKeyPair
Xray.shared.writeGeoInventory(database: String, kind: XrayGeoDatabase, in: URL) throws -> URL
Xray.shared.proxyConfiguration(_ source: XrayAssemblySource, remarks: String? = nil, socksPort: Int? = 10808, httpPort: Int? = nil, dnsRelay: Bool = true, routing: XrayRouting? = nil, dns: XrayDNS? = nil, log: XrayLog? = nil, credentials: XrayCredentials? = nil, environment: [String: String]? = nil, geoCheck: Bool = true, diagnostics: ((String) -> Void)? = nil) throws -> XrayConfig
```

- `version()` answers, for example, "26.11.9", the Xray-core build compiled
  into the framework. `health()` is the watchdog probe: false when nothing is
  running, true when an instance is up and answering, and a throw when the
  bridge itself is wedged. Each call answers within ~5
  seconds (a wedged call throws `.timedOut`). When the bridge is legitimately busy (a launch or ping in
  flight), the probe waits for that work first, so one call can take up to ~25 seconds. Poll it
  on a timer; a throw means rebuild, not retry.
- `findAvailablePorts` asks the engine for TCP ports nothing else on this
  machine is listening on. Nothing is killed or reserved; a port can be taken between the answer and the launch. `excluding`
  skips port numbers already held.
- `verifyAvailablePorts` returns ports that also
  pass a real TCP bind against 127.0.0.1. The engine's answer is a
  snapshot; another process can take a port between the answer and the
  launch. Throws `.bridgeFailed` when not enough
  bindable ports are found, `.invalidInput` for a count below 1. Prefer it for
  any port the engine listens on (entries, metrics); the check
  is best-effort at call time, not a reservation.
- `decodeSubscription` unwraps Age-encrypted subscription
  exports: text starting with the Age armor header decrypts with
  `ageSecret`; other text returns unchanged. It does not parse
  links and does not base64-decode. `configuration(.shareLinks:)` takes a single link, many newline-separated links, a base64 blob,
  or this function's output. Pass the
  `AGE-SECRET-KEY-...` string as `ageSecret` for encrypted exports.
- `generateAgeKeyPair` makes keys for encrypted feeds: `XrayAgeKeyPairKind.x25519`
  gives the classic pair, `.hybrid` folds ML-KEM-768 over it for post-quantum
  resistance. The secret stays on the device (`AGE-SECRET-KEY-...`, keep it
  out of logs); the public half (`age1...`) is publishable.
- `writeGeoInventory` reads a GeoIP/GeoSite `.dat` file and writes every
  code/region with rule and category counts next to it as `<database>.json`;
  `.geosite` maps to hostname databases, `.geoip` to IP ranges. The
  `database` name is the filename without extension (`"geosite"` for
  `geosite.dat`); `directory` is the folder holding the `.dat`. The call returns the
  inventory file's URL.

### Value factories on `Xray.shared`

Factories share the inits' defaults; factories with a
rule throw `.invalidInput`:

```swift
Xray.shared.routingRule(domains:ips:port:network:protocols:inboundTags:destination:) -> XrayRoutingRule
Xray.shared.routing(domainStrategy:rules:final:) -> XrayRouting
Xray.shared.dns(hosts:queryStrategy:servers:) -> XrayDNS
Xray.shared.fakeDNS(ipPool:poolSize:) throws -> XrayFakeDNS
Xray.shared.log(level:access:error:dnsLog:) -> XrayLog
Xray.shared.tun(tag:listen:name:mtu:gateway:dns:userLevel:...:fileDescriptor:sniffing:) throws -> XrayTunEntry
Xray.shared.providerFileDescriptor(from: NSObject) throws -> Int32  // pass the provider's packetFlow
Xray.shared.socksEntry(tag:listen:port:udp:auth:sniffing:) throws -> XrayAssemblySocksEntry
Xray.shared.httpEntry(tag:listen:port:auth:sniffing:) throws -> XrayAssemblyHttpEntry
Xray.shared.dnsRelay(tag:listen:port:address:remotePort:network:) throws -> XrayAssemblyDNSRelay
Xray.shared.credentials(username:password:) -> XrayCredentials
Xray.shared.sniffing(destOverride:enabled:routeOnly:domainsExcluded:metadataOnly:) -> XraySniffing
Xray.shared.options(sniffing:transform:routing:credentials:tun:environment:observatory:geoCheck:dns:fakeDNS:log:metricsPort:) -> XraySessionOptions
Xray.shared.metrics(tag:port:) throws -> XrayMetrics
Xray.shared.observatory(subjectSelector:probeURL:probeInterval:enableConcurrency:) throws -> XrayObservatory
Xray.shared.trafficMonitor(port:host:timeoutSeconds:) throws -> XrayTrafficMonitor
Xray.shared.trafficWatchdog(port:host:interval:stalledAfter:timeoutSeconds:onStall:) throws -> XrayTrafficWatchdog // interval/stalledAfter are TimeInterval seconds
Xray.shared.pingTarget(config:outboundTag:) -> XrayPingTarget
Xray.shared.pingOptions(timeoutSeconds:testURL:) throws -> XrayPingOptions
Xray.shared.geoDownloader(geoIPURL:geoSiteURL:) -> XrayGeoDownloader
Xray.shared.ensureAssets(for:databases:in:geoIPURL:geoSiteURL:) async throws -> URL
```

`throws` marks the ones with a rule: ports are 1 to 65535, the TUN
descriptor is non-negative, and the ping timeout is positive. `providerFileDescriptor`
takes the provider's packet flow as a plain `NSObject` (no NetworkExtension
import needed) and walks its `socket.fileDescriptor` key path with a
capability check at each hop; an iOS release that renames the key throws
`.invalidInput` instead of tripping an Objective-C exception. Re-verify it
per iOS release. `ensureAssets` only downloads databases that are missing or
unreadable. Enum cases
(`.block`, `.plain(...)`, `.proxy`, ...) and engine-made values
(`XrayAgeKeyPair`, snapshots, deltas) need no factories.

### `Xray.shared.ping`: latency through the real path

```swift
let targets = [Xray.shared.pingTarget(config: serverJson)]  // outboundTag nil = engine picks
let options = try Xray.shared.pingOptions(timeoutSeconds: 10, testURL: "https://yourapp.com/ping")
let results = try Xray.shared.ping(targets, options: options)
// XrayPingResult: succeeded, latencyMilliseconds, failureReason?
```

Each measurement completes a full HTTP request through the outbound. Success
proves routing and TLS handshakes work.
Targets pair a server's compact Xray JSON (only its `outbounds` are read)
with an optional outbound tag. Nil lets the engine pick the outbound tagged
`"proxy"`, else the first one. Answers come back in input order, each
carrying `succeeded`, `latencyMilliseconds` (in ms), and,
on failure, `failureReason`. If one entry of the engine's answer does not
parse, that slot holds a synthesized failure result, so `results[i]` still answers `targets[i]`.

Five rules throw `.invalidInput`: no targets, more
than five targets per call (split larger pools into batches), a timeout of
zero or less (seconds, whole-batch deadline), a test URL that is not an
absolute HTTP(S) URL, and a running engine (it
measures in an isolated instance; measuring while running throws
before the call). Blocking; prefer a
background task or `Task.detached`.

The engine fetches the test URL through each outbound. Use a fast, empty endpoint (a `204 No Content` is
ideal); a private endpoint measures the real path.
If that endpoint is down, every target reports failure; check the endpoint before blaming
servers.

### `XrayTrafficMonitor`: live speed and totals

```swift
var assembly = Xray.shared.assembler(.shareLinks(text))
assembly.metricsPort = verifiedPort   // adds the XrayMetrics listener + stats + policy switches
let config = try assembly.assemble()
try session.start(config)

let monitor = try Xray.shared.trafficMonitor(port: verifiedPort)
while running {
    try await Task.sleep(nanoseconds: 1_000_000_000)
    session.usage.advance(try await monitor.snapshot())
    print(session.usage.usedUp, session.usage.usedDown) // real bytes up/down this session
    print(session.usage.usedTotal)                      // their sum, for the data label
}
```

The engine publishes per-tag byte counters on a localhost HTTP
endpoint (`/debug/vars`). Setting `metricsPort` writes the three config pieces that enable it:
the `metrics` listener on `127.0.0.1:port`, an empty `stats` section, and the
four `policy.system` stats switches (merged into the existing policy, never
replacing it). Out-of-range ports throw `.invalidInput` at assembly. A metrics port an inbound already listens on throws too.
Give metrics its own port (from `verifyAvailablePorts`). It binds
loopback only, but any process on the device can reach loopback, and the
endpoint also serves the engine's `pprof` block, so keep it unadvertised
and verify it as with SOCKS.

`snapshot()` returns a `XrayTrafficSnapshot`: per-tag `inbound`/`outbound`
dictionaries of `XrayTrafficCounter` (`up`, `down`, `total`), plus summed
`totalUp`/`totalDown`. A single corrupt counter (past `Int64.max`,
mid-rotation garbage) clamps to zero; other tags still report. The engine counts every byte
twice, once on the
inbound entered, once on the outbound left, so the
totals are 2x the bytes on the wire. Use the outbound side for dashboards:
`uplink`/`downlink` (and their `XrayTrafficDelta` twins, with
`uplinkPerSecond`/`downlinkPerSecond`) count that side only, and
`session.usage` (`XrayDataUsage`) accumulates those across
polls; one `advance` per snapshot is required.
The first snapshot sets the baseline, restarts read as fresh traffic,
and the counters reset on every start. `delta(since:)`
diffs two snapshots into a `XrayTrafficDelta`: per-tag bytes moved in the
interval, totals, and `upPerSecond`/`downPerSecond` derived from the
wall-clock gap. If the engine
restarted between snapshots, the later reading counts as new traffic
rather than going negative. `trafficMonitor` takes `host` (default
`127.0.0.1`; a bare IPv6 literal is bracketed, a `host:port` shape
is rejected) and `timeoutSeconds`
(default 5). Unreachable endpoints and non-200 answers throw
`.bridgeFailed`. A cancelled poll loop rethrows
`CancellationError`; poll failures
keep the last good values
and retry. (`/debug/vars` also
exposes the engine's `pprof` block, not parsed here.)

#### `XrayObservatory`: which outbounds are actually alive

An observatory reports whether each outbound could move traffic. The engine probes each selected outbound
through itself on an interval and publishes the answers on the same XrayMetrics
endpoint:

```swift
var assembly = Xray.shared.assembler(.shareLinks(text))
assembly.metricsPort = verifiedPort
assembly.observatory = try Xray.shared.observatory(
    subjectSelector: ["fast"],        // probe outbound tags with this prefix
    probeInterval: "1m"               // Go duration: "30s", "2m", "1h"
)
let config = try assembly.assemble()

// later, from the same snapshot() call:
let health = snapshot.observatory["fast-v1"]
if health?.alive == true, let ms = health?.delayMilliseconds {
    print("fast-v1: \(ms) ms")
} else {
    print("fast-v1 down:", health?.failureReason ?? "no probe yet")
}
```

`XrayOutboundProbe` fields: `alive`, `delayMilliseconds` (nil when no successful
probe is on record), `failureReason` (the engine's text for the last
failure), `lastSeen`, `lastTry`. Probing costs one network request per
`subjectSelector` match per interval. Without an `observatory` section the field reads
empty; without `metricsPort` there is no place to read the answers. The
factory validates up front: an empty selector, a non-http(s) probe URL, or
a malformed interval (Go durations: `"30s"`, `"1m"`, `"1h"`)
throws `.invalidInput`.

#### `XrayTrafficWatchdog`: fire once per stall, then reset

The watchdog fires on traffic stalls for reconnect loops:

```swift
let watchdog = try Xray.shared.trafficWatchdog(
    port: metricsPort, interval: 10, stalledAfter: 60
) { Task { await rebuild() } }   // hop off: the callback must return fast
watchdog.start()
// ... later, when the session ends:
watchdog.stop()
```

`interval` is the poll cadence, `stalledAfter` the silence that counts as a
stall, and `timeoutSeconds` the per-poll HTTP budget (default 5s). Intervals under 10ms or windows shorter than the interval are rejected.
The fire is latched: one call per episode,
reset by any movement; failed snapshots count as stalls, so a dead
metrics endpoint fires too. An idle tunnel reads as stalled; start the watchdog after first traffic or set the window generously.
`stop()` disarms it; dropping it without stopping is safe. See [Staying
connected](#staying-connected-the-rebuild-recipe) for the loop this
plugs into.

### Geo databases

**The gate.** The engine resolves `geosite:` / `geoip:` entries lazily at
traffic time; a missing file causes silent dead routing. Every `session.build` / `validate` / `start`
checks that the databases the routing and dns sections reference
exist and parse where the engine looks: the document's
`env` first (dotted `xray.location.asset`, then `XRAY_LOCATION_ASSET`, set
via `XraySessionOptions.environment`), then the process environment
under the same spellings, then the engine's fixed fallbacks
(`/usr/local/share/xray`, `/usr/share/xray`, `/opt/share/xray`), and the
executable's directory only when no location is set anywhere (this mirrors
`GetAssetLocation` in Xray-core's `common/platform`). A missing, empty,
or garbage file throws `.geoAssets`, naming the database and every directory
searched. Plain domains and CIDRs never trigger the check;
`XraySessionOptions.geoCheck: false` turns it off. `ext:` references are checked the same way by filename: a bare
`ext:custom.dat:tag` is searched in the candidate directories, an absolute
path is checked where it points. A missing file throws `.geoAssets`.

**The fetch.** The engine only inventories databases it has; fetching is separate:

```swift
let downloader = Xray.shared.geoDownloader()
try await downloader.download(into: dataDir) { progress in
    print("Geo files: \(Int(progress * 100))%")
}
```

Both files download concurrently into `directory` as `geoip.dat` and
`geosite.dat`, replacing same-named files. Defaults point at the lightweight
rule sets; pass `geoIPURL` / `geoSiteURL` (at init or per call) for a
mirror. The callback reports combined 0.0 to 1.0 progress on the main
actor and is optional. Configure URLs before the first download, then treat
the instance as read-only. `XrayGeoDownloader.defaultGeoIPURL` and
`.defaultGeoSiteURL` expose the bundled defaults;
`XrayGeoDatabase.geosite` / `.geoip` name the database a call targets.
`XrayGeoAssets` finds the candidate
directories (document `env`, process environment, the engine's fixed
fallbacks, executable folder as a last resort),
verifies each referenced `.dat` by protobuf framing, and throws
`.geoAssets` for the missing, corrupt, or unreadable file.

**The upkeep.** First launches download; later launches only fill gaps.
`ensureAssets` scans the assembled config (or an explicit list) for
`geosite:` / `geoip:` references and downloads only the databases that are
missing or unreadable. Files already present are never refetched; a
document with plain-domain rules downloads nothing:

```swift
let directory = try await Xray.shared.ensureAssets(for: config, in: dataDir)
let options = Xray.shared.options(environment: ["xray.location.asset": directory.path])
try session.start(.json(config.json), options: options)
```

Omit `for:` to fetch the pair regardless of references, or pass
`databases:` to pin the list. The returned directory goes straight into
`XraySessionOptions.environment`, which is what the gate checks.

### Subscriptions: fetch, unwrap, parse

A subscription is a URL serving a server list as text: one
`vless://` / `trojan://` / `ss://` / `socks://` link per line, a single
link, a base64 blob of those, or an Age-armored
blob. Three stages, three calls:

```swift
// 1. Fetch: plain HTTP, your code or the one-call start below.
let cipher = try String(contentsOf: subscriptionURL, encoding: .utf8)

// 2. Unwrap: Age-decrypt when the panel encrypts; anything else passes
//    through unchanged, so calling it unconditionally is safe.
let plain = try Xray.shared.decodeSubscription(cipher, ageSecret: ageSecretOrNil)

// 3. Parse: links become outbounds through the engine's converter.
let config = try Xray.shared.configuration(.shareLinks(plain))
```

The converter keeps `vless://`, `trojan://`, `ss://`, `socks://`, `hysteria2://`, newline-separated
feeds, and base64 blobs of those. `vmess://`, `hysteria2://`,
`wireguard://`, and raw `{"outbounds":[...]}` JSON blobs are dropped. A
feed of only dropped kinds throws "no valid outbound found". Age armor is
the only encryption the unwrap understands; other encodings must be decoded
beforehand.

The one-call variant fetches fresh every time; nothing is cached, nothing
auto-refreshes. It unwraps, tops up geo assets, and launches under a
deadline, capped at the engine's 16 MiB feed limit:

```swift
try await session.start(
    remoteSubscription: subscriptionURL,
    ageSecret: ageSecretOrNil,
    assetDirectory: dataDir,
    options: Xray.shared.options(metricsPort: verifiedPort),
    deadline: 30,
    timeoutSeconds: 30
)
```

Feeds are capped at 16 MiB with 30-second defaults. Poll the URL on a schedule; the package makes no network
calls between launches.

### `XrayError`: five cases

```swift
XrayError.engineFailed(String)  // the engine refused; the string carries why
XrayError.bridgeFailed(String)  // our side couldn't talk to it or decode its answer
XrayError.invalidInput(String)  // rejected before the call: bad ports, >5 ping
                                 // targets, empty outbounds with .proxy routing,
                                 // oversized (>16 MiB) raw requests, ...
XrayError.geoAssets(String)     // a geosite:/geoip: reference has no readable
                                 // database. See Geo databases for the fix
XrayError.timedOut(String)      // the engine never answered inside the bound:
                                 // deadline starts, feed fetches, health checks
```

`.engineFailed` strings come from the engine ("no valid outbound found") and
can change wording between engine releases. Match on them only
as a last resort. `.invalidInput` and `.geoAssets` are the package's own
errors, safe to switch on. Every case also
sets `recoveryHint` with the next place to look.

### The typed tree: `XrayJSONValue`

`transform` and `patch` work on this enum. It holds null, bool, int,
double, string, array, and object, and it is `Codable`, `Sendable`, and `Hashable`,
with literal and dynamic-member support, so documents build and read without
casts:

```swift
var doc: XrayJSONValue = ["log": ["loglevel": "warning"]]  // dictionary literal
doc["log"]?["loglevel"] = "error"        // write through subscripts
doc.log?.loglevel?.stringValue           // "error", via dynamic members
doc["missing"]                           // nil. Reading is nil-safe, never traps
doc.inbounds?[0]?["tag"]?.stringValue    // index, then field, then typed read
```

Subscripts return optionals (nil for missing or mistyped paths); typed
accessors (`isNull`, `boolValue`, `intValue`, `doubleValue`, `stringValue`,
`arrayValue`, `objectValue`) do the same. Assigning nil through a subscript
removes the key. `XrayJSONObject` is `[String: XrayJSONValue]`, the shape
of every configuration document. Integers decode as ints (never
promoted to doubles), so ports and pool sizes round-trip exactly.
Serialization sorts keys, so two builds of the same intent produce identical
text.

### Raw bridge

The engine's protocol is a single JSON call:
`{"apiVersion":3,"method":"...","payload":{...}}` in,
`{"success":Bool,"data":...,"error":"..."}` out. To use a new
upstream capability before this wrapper covers it, bypass it:

```swift
let request = #"{"apiVersion":3,"method":"xrayVersion"}"#
let response = try Xray.shared.sendRawRequest(request)
print(response)
```

`sendRawRequest` throws `XrayError` on engine-reported failure and frees the
engine's malloc'd answer. Requests over 16 MiB are rejected as
`.invalidInput` before crossing the bridge. An `apiVersion`
the engine does not know fails with "unsupported apiVersion"; that failure signals
the embedded engine advanced. Prefer the wrapper's public methods. `Xray.shared.sendRawRequest(_:)`
sends a raw JSON document through the same serial lane; a direct bridge call would queue-hop around the lane that
serializes every other call.

## Choosing a server: ping, then connect

One-shot `ping` requires the engine stopped; it measures through an isolated
instance. Fetch servers, ping
them idle, connect the winner, then use the observatory. Split
the feed into one link per row, convert each to JSON, measure, sort:

```swift
let links = feed.components(separatedBy: .newlines)
    .map { $0.trimmingCharacters(in: .whitespaces) }
    .filter { !$0.isEmpty && !$0.hasPrefix("#") }

let targets = try links.map {
    Xray.shared.pingTarget(config: try Xray.shared.configuration(.shareLinks($0)).json)
}
let results = try Xray.shared.ping(targets,
    options: try Xray.shared.pingOptions(timeoutSeconds: 10))
// results[i].succeeded, .latencyMilliseconds, .failureReason? In input order
```

The same five rules throw before the engine is touched. Failed measurements normalize to 0 ms with a
`failureReason`. The engine's `10000`/`11000` sentinels never leak. Once
connected, read `snapshot().observatory`: it
covers only outbounds in the running config.

## iOS tunnel provider: the whole start path

Order: network settings first, descriptor second, launch third, counters after.

```swift
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private var session = Xray.shared.newSession()
    private var monitor: XrayTrafficMonitor?

    override func startTunnel(options: [String: NSObject]?) async throws {
        // 1. Routes and XrayDNS at the utun interface, before anything moves.
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.ipv4Settings = {
            let v4 = NEIPv4Settings(addresses: ["198.18.0.2"], subnetMasks: ["255.255.0.0"])
            v4.includedRoutes = [NEIPv4Route.default()]
            return v4
        }()
        settings.dnsSettings = NEDNSSettings(servers: ["198.18.0.1"])
        try await setTunnelNetworkSettings(settings)

        // 2. The descriptor handoff: one guarded read, verified per iOS release.
        let fd = try Xray.shared.providerFileDescriptor(from: packetFlow)

        // 3. Assemble around it. No local entries in TUN mode; metrics on
        //    loopback for counters and observatory answers.
        var a = Xray.shared.assembler(.shareLinks(serverFeed))
        a.socks = nil
        a.dnsRelay = nil
        a.tun = try Xray.shared.tun(
            gateway: ["198.18.0.1/15"],
            autoSystemRoutingTable: ["0.0.0.0/0"],
            fileDescriptor: fd
        )
        a.routing = Xray.shared.routing(final: .proxy)
        a.metricsPort = 24242
        let config = try a.assemble()

        // 4. Provider gate, then launch under a deadline. Never sync here.
        let opts = Xray.shared.options(
            tun: a.tun, metricsPort: 24242,
            environment: ["xray.location.asset": geoDir.path]
        )
        let issues = try session.preflightIssues(.json(config.json), options: opts)
        guard issues.isEmpty else { throw ProviderError.misconfigured(issues) }
        try await session.start(config, options: opts, deadline: 20)

        // 5. Counters after launch; never a read-packets loop. The engine
        //    owns the fd and reads it itself.
        monitor = try Xray.shared.trafficMonitor(port: 24242)
    }

    override func stopTunnel(with reason: NEProviderStopReason) async {
        monitor = nil
        try? session.stop()   // safe when idle; forensics kept for the report
    }
}
```

`preflightIssues` before every launch reports a missing descriptor and a non-loopback listen
as values. `deadline:` bounds the start inside the provider's time budget; sync
starts have no bound and do not belong here. Install the VPN configuration
once (Settings → VPN).

## Testing your app: mock the session

`XraySessionProviding` is the session's protocol. Type the app's
dependency as the protocol, inject `newSession()` in production and a stub
in tests. The stub starts no engine and touches no network:

```swift
final class FakeSession: XraySessionProviding {
    var logger: ((String) -> Void)?
    var connectedSince: Date?
    private(set) var started: [String] = []

    // A canned document costs no launch: configuration(.json) stores text
    // untouched, and there is nothing to build against the engine.
    func build(_ source: XrayConfigSource, options: XraySessionOptions?) throws -> XrayConfig {
        try Xray.shared.configuration(.json(#"{"inbounds":[],"outbounds":[]}"#))
    }
    func start(_ config: XrayConfig) throws {
        started.append(config.json)
        connectedSince = Date()
    }
    func stop() throws { connectedSince = nil }
    func isRunning() throws -> Bool { connectedSince != nil }
    // ... the remaining starts, validates, preflights, and log tails
    // record-and-answer the same way; the extension's defaulted overloads
    // forward to these full forms, so a mock implements each shape once.
}
```

Construct with `Xray.shared.newSession()` in production and `FakeSession()` in tests; assert on `started` for launch order.
For document tests, skip the fake: `build`,
`validateOffline`, and `preflightIssues` run launch-free against the
real session, so asserting on `config.json` text needs no
mock.

## Troubleshooting

- **"unsupported apiVersion".** XTLS/libXray bumped its bridge protocol. Update `protocolVersion` in
  `Sources/CoreXray/Calls/EngineTransport.swift`
  from `LibXrayAPIVersion` in upstream `invoke_model.go`, and open an issue so the next core-update PR carries the fix.
- **"no valid outbound found".** The engine declined every entry passed.
  The bundled converter keeps `vless://`, `trojan://`, `ss://`, `socks://`,
  and `hysteria2://` (plus base64 of those) and drops `vmess://`,
  `wireguard://`, and `{"outbounds":[...]}` JSON. A feed of only dropped
  kinds throws this. A bare `vless://uuid@host:443` without scheme defaults
  will not build. Validate with `validate()` for detail on a JSON
  config.
- **Linker failures mentioning `Sec*` or `res_9_*` symbols.** The app linked
  the binary target directly instead of through `CoreXray`.
  Depend on the `CoreXray` product, which owns the framework and library
  linkage.
- **Package resolution hangs or fails on "unsupported platform".** The
  framework has no watchOS/visionOS slices; those destinations cannot use
  this package.

## Staying connected: the rebuild recipe

The engine is process-global and silent when it dies: network changes,
sleep/wake, or a crash leave the tunnel up with nothing moving.

1. **Liveness.** Poll `session` counters. `health()`
   proves the bridge answers; advancing `uplink/downlink` proves traffic
   moves. `XrayTrafficWatchdog` calls `onStall` after
   `stalledAfter` with no movement (latched; one fire per episode, reset by
   any traffic). An idle tunnel reads as stalled; start it after first
   traffic or set the window generously:

   ```swift
   let watchdog = try engine.trafficWatchdog(port: metricsPort, stalledAfter: 60) {
       Task { await rebuild() }   // hop off the watchdog's task
   }
   watchdog.start()
   ```

2. **Path changes.** Watch `NWPathMonitor` in the app (app-owned; the package never owns it). On an unsatisfied path, debounce ~2s, then rebuild.
3. **Rebuild.** `stop()` is safe when idle, so rebuild unconditionally:
   `try? session.stop()`, then `start(remoteSubscription:deadline:)` (or the
   assemble path) with backoff 1s → 2s → 4s capped, then report the failure
   to the user instead of retrying forever. Prefer the async deadline start
   in providers: a thrown error is recoverable, a watchdog kill
   of an overstaying sync start is not.
4. **Forensics.** When a rebuild fires, attach `session.recentLogs()` and
   `session.recentEngineLogs()` to the report.

## Credits

Engine work: [XTLS team](https://github.com/XTLS/libXray)
and [Xray-core](https://github.com/XTLS/Xray-core). This repo references
their Apple builds in SwiftPM form. License: see
`LICENSE`.

## Examples: step-by-step guides

Walkthroughs in [`Examples/`](Examples/), one file per
task:

1. [`01-full-json.md`](Examples/01-full-json.md). Running the core from
   a full JSON document: load, validate, launch, stop.
2. [`02-assembler-proxy-and-tun.md`](Examples/02-assembler-proxy-and-tun.md).
   Assembling documents in proxy mode (local entries, routing, DNS,
   logging) and TUN mode (fd hand-off, preflight, no dead listeners).
3. [`03-traffic-stats.md`](Examples/03-traffic-stats.md). Reading stats:
   `uplink`/`downlink` vs doubled totals, per-second speeds from deltas,
   observatory probes, the stall watchdog.
4. [`04-health-and-status.md`](Examples/04-health-and-status.md).
   Checking core status: `isRunning`, `version`, `health`,
   `connectedSince`, forensics, provider preflight.
5. [`05-logging.md`](Examples/05-logging.md). Writing the log (live sink
   + engine log files) and reading it back (ring buffer, tails, the
   disconnect report).
6. [`06-ping.md`](Examples/06-ping.md). Pinging one config or all
   configs: conversion first, batching, timeout/test-URL rules, observatory
   use while connected.
7. [`07-network-extension.md`](Examples/07-network-extension.md).
   Setting up the Network Extension: target, entitlements, app group,
   the provider start path, the app-side manager.
8. [`08-subscriptions.md`](Examples/08-subscriptions.md). From
   subscription URL to running engine: fetch, Age-unwrap, parse, launch.
9. [`09-stay-connected.md`](Examples/09-stay-connected.md). Watchdog →
   health → rebuild → preflight: the reconnect loop.
