import Foundation

/// Entry point for the bundled libXray engine. Access via `Xray.shared`.
/// Typed API lives in `Kit/`; `Calls/` holds the engine plumbing.
/// `sendRawRequest(_:)` is the escape hatch for untyped upstream calls.
///
/// Sessions multiply but the engine does not: one instance per process.
/// Starting a second session replaces the first; every start calls
/// `replaceRunningInstance()` first. Staleness guards are per-launch, so
/// concurrent sessions are safe.
///
/// Layout: `Xray.swift` is only this declaration. One type per file.
public final class Xray: Sendable {
    /// The one engine owner in the process. All engine traffic is serialized
    /// through the transport lane, so the shared instance is safe from any
    /// thread or actor.
    public static let shared = Xray()

    /// Only `shared` exists: one engine per process, one owner.
    private init() {}
}
