# 08. Subscriptions: from URL to running engine

Panels serve server lists as text at a URL: one share link per line, a
single link, a base64 blob, or, for panels that encrypt, an Age-armored
blob. Three stages run on every launch. Nothing is cached between launches.

## Step 1. Fetch

```swift
// Plain HTTP. Your code owns policy: timeout, ETag/If-Modified-Since,
// polling schedule. The package never phones home between launches.
var request = URLRequest(url: subscriptionURL)
request.timeoutInterval = 30
let (data, _) = try await URLSession.shared.data(for: request)
let cipher = String(decoding: data, as: UTF8.self)
```

## Step 2. Unwrap

```swift
// Age-decrypt when the panel encrypts; ANY other text passes through
// unchanged, so calling it unconditionally is safe. It does not parse
// links and does not base64-decode. That is the next step's job.
let plain = try engine.decodeSubscription(cipher, ageSecret: ageSecretOrNil)
```

The `AGE-SECRET-KEY-...` string comes from the panel alongside the URL.
No secret and no armor header → the text returns as-is.

## Step 3. Parse and launch

```swift
// Links become outbounds through the engine's converter. Keeps vless,
// trojan, ss, socks, hysteria2 (and base64 blobs of those); drops vmess,
// wireguard, and raw {"outbounds":[...]} JSON. A feed of
// only dropped kinds throws "no valid outbound found". Report that
// as "no supported servers in this subscription", not a crash. A feed
// that is a full JSON document does not go through this path: hand it
// to configuration(.json(...)) instead (the one-call variant below
// routes it there on its own).
let config = try engine.configuration(.shareLinks(plain))

// Geo top-up when routing references it, then launch:
if routingNeedsGeo {
    let dir = try await engine.ensureAssets(for: config, in: geoDir)
    try await session.start(config, options: engine.options(
        environment: ["xray.location.asset": dir.path],
        metricsPort: 24242
    ))
} else {
    try await session.start(config)
}
```

## The one-call variant

Fetch, unwrap, top up geo assets, and launch under a deadline. Every
call runs fresh and stores nothing. Feeds are capped at the engine 16 MiB
limit. The fetch plus the geo top-up share one `timeoutSeconds` budget
enforced by a wall clock, not the request idle timer: a server that drips
bytes still ends in about `timeoutSeconds`. The launch runs under the
separate `deadline`, so the whole call ends within about `timeoutSeconds`
plus `deadline`. A feed that parses as a JSON object launches as a full
document; anything else converts as share links. JSON feeds are scrubbed
before launch: only the asset-directory `env` keys survive, and inbounds
must bind loopback. Bigger or slower fails:

```swift
try await session.start(
    remoteSubscription: subscriptionURL,
    ageSecret: ageSecretOrNil,
    assetDirectory: geoDir,
    options: engine.options(metricsPort: 24242),
    deadline: 30,
    timeoutSeconds: 30
)
```

Use the manual three stages when the UI needs the server list (names,
ping ranking, see `06-ping.md`). Use the one-call form for reconnect
buttons. Asset-directory precedence inside the one-call form:
`options.environment` first, then `xray.location.asset` the feed text
carries, then `assetDirectory`.

## Single-link input

A lone `vless://...` is a one-line feed. It takes
the same path, with no special case:

```swift
try engine.validate(.shareLinks(pasted))   // cheapest bad-input rejection
let config = try engine.configuration(.shareLinks(pasted))
```

`remarks` from the link `#fragment` survive conversion and land in the
document. That is the server name the list shows.
