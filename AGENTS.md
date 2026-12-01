# AGENTS.md — CoreXray-Swift

Typed SwiftPM wrapper over XTLS/libXray (binary `LibXray.xcframework` + Swift
module `CoreXray`). Consumers pin with `.upToNextMinor`.

## Verify

```bash
swift build -Xswiftc -warnings-as-errors   # zero warnings tolerated
swift test -Xswiftc -warnings-as-errors    # 249 tests, must all pass
swift test --filter LifecycleTests         # one suite; --filter <ClassName>
```

First resolve downloads a ~100 MB zip from XTLS and caches it per checksum;
later builds reuse the cache. `Tests/` use `HTTPStub` (no real network), but
several suites launch the real engine locally — the engine is process-global
and singular, so each test file stops it in `tearDown`; never start a second
engine alongside the suite.

## Layout

- `Sources/CoreXray/Xray.swift` — entry only (`Xray.shared`).
- `Sources/CoreXray/Kit/` — the entire public API, one type per file,
  all extensions of `Xray` (factories) or standalone values. Value inits are
  internal; callers build values through `Xray.shared` factories.
- `Sources/CoreXray/Calls/` — internal engine plumbing, one class per file.
  `EngineTransport.swift` is the only file that touches the C bridge.
- `Tests/CoreXrayTests/` — one file per feature area (`Routing`, `Config`,
  `Transport`, `Session`, `Assembly`, `Supervision`, `Traffic`, `Geo`, `Ping`,
  `Lifecycle`, `ProviderFlow`, `DNS`, `Factory`, `JSON`, `Xray`). No junk-drawer
  files, no duplicate tests; names and comments state the verified behavior.
- `scripts/` — `update_package.py` / `pr_notes.py`, used by workflows only.

## Rules

- **Library code: no `Any`, no casts, no force-unwraps.** Wire strings stay
  internal; the public surface is typed values via `Xray.shared`.
- **Clean-break versioning**: no `@available` shims, no deprecated aliases.
  A rename removes the old name.
- **`///` doc comments on all public API**; no inline comments unless the
  behavior is non-obvious.
- **Engine applies document `env` process-wide** on launch (`runXray` /
  `testXray`). `validate()` deliberately uses an env-less copy. Touching
  `Session.swift`, `Config.swift`, or `Geo.swift` without knowing this leaks
  state across launches — see README "Concepts" 2–5.
- **Do not commit, push, or tag unless explicitly asked.** Do not create or
  publish releases either. Uncommitted working tree is the default end state.
- **Tests must stay categorized, deduplicated, and green** — verify by running
  them, never by reading alone.

## Commits

Conventional Commits: `feat:`, `fix:`, `refactor:`, `test:`, `docs:`,
`ci:`, `chore:`. Add a scope as `type(scope):` only when the change is
confined to one component (`fix(tun): …`, `test(routing): …`,
`ci(verify): …`); otherwise omit it. `feat` = new behavior, `fix` = bug
fix, `refactor` = behavior-preserving change, `test` = tests only,
`docs` = documentation, `ci` = workflows/automation, `chore` =
dependencies/tooling.

When implementing or refactoring, follow the 3-step cycle:

1. `feat(scope):` or `refactor(scope):` — implement or refactor
2. `test(scope):` — add or update tests
3. `docs(scope):` — update AGENTS.md, README, or doc comments if needed

Use `fix(scope):` for bug fixes and `chore(scope):` for maintenance tasks
(dependencies, CI, tooling).

## By design

- The engine converter **drops `vmess://`, `wireguard://`, and raw
  `{"outbounds":[...]}` JSON blobs** (upstream limitation, verified live).
  A feed of only those throws "no valid outbound found". That is the
  engine's answer, not a wrapper bug.
- **Unknown top-level config sections are ignored**, matching the engine.
  Only the removed legacy `reverse` portal is rejected.
- A test-only or docs-only change that leaves CI's macOS jobs skipped is
  working as intended — see the `code`/`tests` filters in `ci.yml`.

## References

- Upstream engine: [XTLS/libXray releases](https://github.com/XTLS/libXray/releases)
  (binary asset + pin; ships no notes) and
  [XTLS/Xray-core releases](https://github.com/Xray-core/releases) (changelog
  source for core bumps and publish-time notes).
- MCP: use the `github` server for repo/Actions work when available, and
  `context7` for current upstream (libXray/Xray-core) documentation instead
  of guessing at engine behavior. Use the `xcode` server when the task
  needs a simulator destination or Xcode-run tests and diagnostics
  (`XcodeListRunDestinations`, `RunAllTests`/`RunSomeTests`); the CLI
  (`swift build`, `swift test`) stays the source of truth. Use the `jev`
  server for judgment tasks — classifying free-form `.engineFailed`
  strings (rewritten per engine release, never switch on them) and
  auditing values extracted from subscription feeds — via the
  `typesafe-ai` skill's patterns.

## Releases (maintainer flow, for publish time)

- Version is `Epoch.Major.Minor`; epoch is the pinned core with dots removed
  (`v26.11.9` → `261109`). Core moves arrive as `core/v*` PRs (two manifest
  lines only); the tag freezes it.
- Tag releases with an empty commit:
  `chore: tag <version>` (empty commit) + the bare version tag. The tag
  always points at a commit that names the release; never tag a code
  commit directly.
- Tag push drafts the release via `verify.yml` → `Draft a Release`, with an
  auto Core `vOld` → `vNew` line. NEW/CHANGES/FIXES are filled by hand **from
  the behavioral diff between releases, never from commit messages**, then
  published by hand. The workflow never publishes.
- CI (`verify.yml` via `ci.yml`) skips docs-only pushes and tagged SHAs
  (Release owns those); `core-update.yml` verifies bump branches itself
  because token-opened PRs trigger no CI.
