import Foundation

// Engine lifecycle and identity: version, state, launch, stop, and the raw
// escape hatch. It performs no validation. The Kit layer in
// `Kit/Lifecycle.swift` and `XraySession` decide when these run.

internal final class LifecycleCalls {
    /// Never instantiated: all members are static.
    private init() {}

    private struct EngineVersion: Decodable, Sendable {
        let version: String
    }

    private struct EngineState: Decodable, Sendable {
        let running: Bool
    }

    internal static func version() throws -> String {
        try EngineTransport.ask(.engineVersion, as: EngineVersion.self).version
    }

    internal static func isRunning() throws -> Bool {
        try EngineTransport.ask(.engineState, as: EngineState.self).running
    }

    /// Async variants: same calls, no parked pool thread. Async start
    /// paths use these; sync paths keep the variants above.
    internal static func versionAsync() async throws -> String {
        try await EngineTransport.askAsync(.engineVersion, as: EngineVersion.self).version
    }

    internal static func isRunningAsync() async throws -> Bool {
        try await EngineTransport.askAsync(.engineState, as: EngineState.self).running
    }

    internal static func launchAsync(_ configuration: String) async throws {
        try await EngineTransport.acknowledgeAsync(.launchEngine, payload: Xray.ConfigPayload(xrayJson: configuration))
    }

    internal static func stopAsync() async throws {
        try await EngineTransport.acknowledgeAsync(.stopEngine)
    }

    internal static func launch(_ configuration: String) throws {
        try EngineTransport.acknowledge(.launchEngine, payload: Xray.ConfigPayload(xrayJson: configuration))
    }

    internal static func stop() throws {
        try EngineTransport.acknowledge(.stopEngine)
    }

    internal static func rawRequest(_ request: String) throws -> String {
        // Size-checked inside the transport, against the final text.
        let response = try EngineTransport.rawCall(request, source: "rawRequest")
        try EngineTransport.resolvedStatus(
            envelope: EngineTransport.envelope(of: response, as: XrayJSONValue?.self)
        )
        return response
    }
}
