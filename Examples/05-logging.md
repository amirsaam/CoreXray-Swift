# 05. Logging: writing the log and reading it back

Two independent streams exist. The sink receives every line live. The
engine log files persist for tailing. Set up both.

## Step 1. The live sink

```swift
// Passed once, called per line on the caller's thread: keep it cheap
// and thread-safe. Optional. Without it, lines go to the ring buffer
// only (Step 3 still works for recent history).
let session = engine.newSession { line in
    print("[xray]", line)
}
```

For a file-backed sink, append under a serial queue. Never block
the caller:

```swift
let logQueue = DispatchQueue(label: "xray.log")
let session = engine.newSession { line in
    logQueue.async { logHandle.write((line + "\n").data(using: .utf8)!) }
}
```

## Step 2. The engine's log files

The sink is live-only. Persistence is the `log` section job. Point it
at files in the assembly (or `options`); the engine writes there:

```swift
var a = engine.assembler(.shareLinks(feed))
// .warning keeps the files small; .debug is for chasing one bug, then off.
a.log = engine.log(
    level: .warning,          // XrayLogLevel: .debug .info .warning .error .none
    access: accessFile.path, // connection log. Large; omit unless debugging
    error: errorFile.path     // error log. The one forensics reads
)
```

Levels set engine verbosity, not routing. `.none` writes nothing.
`.error` writes only failures. Access logs grow fast. Ship `.warning` plus
the error file by default; escalate per session when a user reports
a drop.

## Step 3. Reading back

```swift
// The ring: last 200 lifecycle notes (launches, stops, gates), no files
// involved, works in any state. Your "events" tab.
session.recentLogs()

// The engine's own files, tailed from disk. Throws .invalidInput naming
// the file when the running document never set that path. The common
// cause is launching raw JSON with no "log" section.
let errors = try session.recentEngineLogs(.error, lines: 100)   // default kind
let access = try session.recentEngineLogs(.access, lines: 50)
```

Behaviors to know:

- `stop()` does NOT clear the recorded paths. The tail survives.
  The next `start` overwrites them with its own document paths.
- Every launch path records: assembly, raw JSON (parsed best-effort for
  the log section), remote subscription. No path is silently skipped.
- Tails are capped (256 KiB from the end), so a gigabyte access log
  cannot exhaust the reader.

## Step 4. The disconnect report

```swift
func disconnectReport() -> String {
    var lines = ["state: \(session.connectedSince == nil ? "down" : "up")"]
    lines += session.recentLogs().suffix(20)
    lines += (try? session.recentEngineLogs(.error, lines: 40)) ?? ["no engine log"]
    return lines.joined(separator: "\n")
}
```

Attach this to the feedback email or crash report. It distinguishes
server-dead, network-dead, and app-killed without user input.
