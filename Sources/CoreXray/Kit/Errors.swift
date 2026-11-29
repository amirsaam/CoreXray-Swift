import Foundation

// Failures from the engine or the bridge. Catch sites discriminate by case
// instead of parsing message text.

public enum XrayError: Swift.Error, LocalizedError, Sendable {
    /// The engine answered with success=false; the message is its complaint.
    case engineFailed(String)

    /// Bridge failure: undecodable envelope, unserializable document,
    /// unreadable file, or a transport step that produced no answer.
    case bridgeFailed(String)

    /// Unusable input: not JSON, not an object, unknown shape.
    case invalidInput(String)

    /// Ran past its time budget: a start that never came up, a health check
    /// against a wedged bridge.
    case timedOut(String)

    /// A referenced `geosite:`/`geoip:` database is not readable where the
    /// engine looks. The message names every searched file.
    case geoAssets(String)

    public var errorDescription: String? {
        switch self {
        case .engineFailed(let message),
             .bridgeFailed(let message),
             .invalidInput(let message),
             .timedOut(let message),
             .geoAssets(let message):
            return message
        }
    }

    /// Next step for each failure.
    public var recoveryHint: String? {
        switch self {
        case .engineFailed:
            return "the engine refused the operation — for configs, validate(...) shows its complaint; for anything else the message says what it wanted"
        case .bridgeFailed:
            return "something outside the engine failed — the message names the step (fetch, metrics, log tail, envelope): check that step before retrying"
        case .invalidInput:
            return "the input was unusable before reaching the engine — check the call's documented rules"
        case .timedOut:
            return "the engine did not answer in time — for a start, check geo assets and listener ports, then health(); a wedged bridge needs a process restart"
        case .geoAssets:
            return "fetch the database with XrayGeoDownloader into a searched directory, or pass xray.location.asset through XraySessionOptions.environment"
        }
    }
}

