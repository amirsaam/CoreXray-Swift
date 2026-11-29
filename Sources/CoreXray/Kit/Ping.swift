import Foundation

// Per-server latency measurement. Validated here before crossing the bridge.

/// One server to measure: compact Xray JSON holding its `outbounds` and the
/// tag of the outbound the request uses. Nil tag selects `"proxy"` if
/// present, else the first outbound.
///
/// ```swift
/// Xray.shared.pingTarget(
///     config: #"{"outbounds":[{"tag":"proxy","protocol":"vless",...}]}"#,
///     outboundTag: "proxy"
/// )
/// ```
public struct XrayPingTarget: Encodable, Sendable {
    public var config: String
    public var outboundTag: String?

    internal init(config: String, outboundTag: String? = nil) {
        self.config = config
        self.outboundTag = outboundTag
    }

    enum CodingKeys: String, CodingKey {
        case config = "xrayJson"
        case outboundTag
    }
}

/// Measurement result for one target of `Xray.shared.ping`.
public struct XrayPingResult: Decodable, Sendable {
    /// True when a full request completed inside the timeout.
    public let succeeded: Bool

    /// Milliseconds from request start to completion. Zero on failure:
    /// engine sentinels (10000 for timeouts, 11000 for routing failures)
    /// normalize to zero; the reason stays in `failureReason`.
    public let latencyMilliseconds: Int

    /// Engine failure reason when `succeeded` is false. Timeouts read as
    /// context-deadline errors and refused routes as transport errors.
    public let failureReason: String?

    /// Synthesized locally when one target answer does not parse. The slot
    /// still answers its target. Public so fakes can answer without a
    /// running engine.
    public init(succeeded: Bool, latencyMilliseconds: Int, failureReason: String?) {
        self.succeeded = succeeded
        self.latencyMilliseconds = latencyMilliseconds
        self.failureReason = failureReason
    }

    enum CodingKeys: String, CodingKey {
        case succeeded = "success"
        case latencyMilliseconds = "delay"
        case failureReason = "error"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let succeeded = try container.decode(Bool.self, forKey: .succeeded)
        let delay = try container.decode(Int.self, forKey: .latencyMilliseconds)
        self.succeeded = succeeded
        self.latencyMilliseconds = succeeded ? delay : 0
        self.failureReason = try container.decodeIfPresent(String.self, forKey: .failureReason)
    }
}

/// Knobs for `Xray.shared.ping`.
public struct XrayPingOptions: Sendable {
    /// Whole-batch deadline in seconds.
    public var timeoutSeconds: Int

    /// The HTTP endpoint fetched through every outbound.
    public var testURL: String

    internal init(
        timeoutSeconds: Int = 10,
        testURL: String = "https://www.google.com/generate_204"
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.testURL = testURL
    }
}

extension Xray {
    /// Measures connect latency, opening one engine connection per target.
    /// Each measurement completes a full HTTP request; success confirms
    /// routing and TLS complete. Blocks until all finish or the deadline
    /// passes.
    ///
    /// Requires the engine stopped; measuring while running throws
    /// `.invalidInput`. Checked at call time, so a racing start still fails
    /// at the engine. At most five targets per call.
    public func ping(_ targets: [XrayPingTarget], options: XrayPingOptions? = nil) throws -> [XrayPingResult] {
        guard !targets.isEmpty else {
            throw XrayError.invalidInput("ping needs at least one target")
        }
        let options = try options ?? pingOptions()
        guard targets.count <= 5 else {
            throw XrayError.invalidInput("ping measures at most 5 targets at once; split larger pools into batches")
        }
        // Inputs are checked before touching the engine. Results stay
        // positional: result[i] answers target[i]. Empty config fails with
        // its index; empty tag fails because "" matches no outbound while
        // nil selects the default.
        for (index, target) in targets.enumerated() {
            guard !target.config.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw XrayError.invalidInput("ping target at index \(index) has an empty config")
            }
            if let tag = target.outboundTag, tag.isEmpty {
                throw XrayError.invalidInput("ping target at index \(index) has an empty outboundTag: use nil for the default outbound, not \"\"")
            }
        }
        guard options.timeoutSeconds > 0 else {
            throw XrayError.invalidInput("ping timeout must be greater than zero seconds")
        }
        guard let url = URL(string: options.testURL),
              let scheme = url.scheme, scheme == "http" || scheme == "https",
              url.host != nil else {
            throw XrayError.invalidInput("ping testURL must be an absolute HTTP or HTTPS URL")
        }
        if try LifecycleCalls.isRunning() {
            throw XrayError.invalidInput("ping needs the engine stopped: stop the session first, measure, then start again")
        }
        return try PingCalls.measure(targets: targets, timeout: options.timeoutSeconds, url: options.testURL)
    }

    // MARK: - Types

}

// Value factories for ping inputs. The timeout is checked here so a bad
// value fails before the engine stops.
extension Xray {
    public func pingTarget(config: String, outboundTag: String? = nil) -> XrayPingTarget {
        XrayPingTarget(config: config, outboundTag: outboundTag)
    }

    public func pingOptions(
        timeoutSeconds: Int = 10,
        testURL: String = "https://www.google.com/generate_204"
    ) throws -> XrayPingOptions {
        guard timeoutSeconds > 0 else {
            throw XrayError.invalidInput("ping timeout must be greater than zero seconds")
        }
        guard let url = URL(string: testURL),
              let scheme = url.scheme, scheme == "http" || scheme == "https",
              url.host != nil else {
            throw XrayError.invalidInput("ping testURL must be an absolute HTTP or HTTPS URL")
        }
        return XrayPingOptions(timeoutSeconds: timeoutSeconds, testURL: testURL)
    }
}
