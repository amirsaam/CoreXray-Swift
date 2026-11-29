import Foundation

// Latency measurement through the engine. Validation lives in `Kit/Ping.swift`.


internal final class PingCalls {
    /// Never instantiated: all members are static.
    private init() {}

    internal static func measure(
        targets: [XrayPingTarget],
        timeout: Int,
        url: String
    ) throws -> [XrayPingResult] {
        let payload = Xray.PingTaskPayload(configs: targets, timeout: timeout, url: url)
        let response = try EngineTransport.send(.ping, payload: payload)
        // Strict path first; keep its failure so the fallback can report
        // both causes.
        let strictOutcomes: [XrayPingResult]?
        let strictError: Error?
        do {
            let answers = try EngineTransport.envelope(of: response, as: Xray.PingAnswers.self)
            strictOutcomes = try EngineTransport.resolved(answers).outcomes
            strictError = nil
        } catch {
            strictOutcomes = nil
            strictError = error
        }
        // Missing `results` is a shape error, not an empty batch.
        if let strictOutcomes {
            guard strictOutcomes.count == targets.count else {
                throw XrayError.bridgeFailed(
                    "the engine answered \(strictOutcomes.count) measurements for \(targets.count) targets: result[i] would no longer answer targets[i]"
                )
            }
            return strictOutcomes
        }
        // One bad entry must not poison the batch: decode element-wise so
        // result[i] still answers target[i].
        let rawOutcomes: [XrayJSONValue]
        do {
            let raw = try EngineTransport.envelope(of: response, as: Xray.RawPingAnswers.self)
            rawOutcomes = try EngineTransport.resolved(raw).outcomes
        } catch {
            throw XrayError.bridgeFailed(
                "ping answers undecodable (strict: \(strictError.map { "\($0)" } ?? "none"); raw: \(error))"
            )
        }
        guard rawOutcomes.count == targets.count else {
            throw XrayError.bridgeFailed(
                "the engine answered \(rawOutcomes.count) measurements for \(targets.count) targets: result[i] would no longer answer targets[i]"
            )
        }
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var parsedAny = false
        let results: [XrayPingResult] = rawOutcomes.map { element in
            let data: Data
            do {
                data = try encoder.encode(element)
            } catch {
                // Names our side, not the engine.
                return XrayPingResult(
                    succeeded: false,
                    latencyMilliseconds: 0,
                    failureReason: "client could not re-encode the engine's measurement: \(error.localizedDescription)"
                )
            }
            if let result = try? decoder.decode(XrayPingResult.self, from: data) {
                parsedAny = true
                return result
            }
            // Local fallback marker, distinct from an engine-measured failure.
            return XrayPingResult(
                succeeded: false,
                latencyMilliseconds: 0,
                failureReason: "client fallback — the engine answered with an undecodable measurement"
            )
        }
        // Zero parseable signals an unreadable schema. Throw with both causes
        // instead of reporting live servers as down.
        guard parsedAny else {
            throw XrayError.bridgeFailed(
                "ping answers undecodable (strict: \(strictError.map { "\($0)" } ?? "none"); raw: no element parsed as a measurement)"
            )
        }
        return results
    }
}

extension Xray {
    internal struct PingTaskPayload: Encodable, Sendable {
        let configs: [XrayPingTarget]
        let timeout: Int
        let url: String
    }

    internal struct PingAnswers: Decodable, Sendable {
        let outcomes: [XrayPingResult]

        enum CodingKeys: String, CodingKey {
            case outcomes = "results"
        }
    }

    /// Untyped-outcome envelope for the element-wise fallback.
    internal struct RawPingAnswers: Decodable, Sendable {
        let outcomes: [XrayJSONValue]

        enum CodingKeys: String, CodingKey {
            case outcomes = "results"
        }
    }
}
