import Foundation

// Share-link conversion, config validation, and subscription unwrapping.
// Dropped entries die inside the engine; an empty conversion reports as
// `.engineFailed` for the Kit layer to reword.

internal final class ConfigCalls {
    /// Never instantiated: all members are static.
    private init() {}

    internal static func convert(shareLinks: String, ageSecret: String?) throws -> String {
        let value = try EngineTransport.resolved(
            EngineTransport.envelope(
                of: try EngineTransport.send(
                    .configFromShareLinks,
                    payload: Xray.TextSnapshot(text: shareLinks, ageSecret: ageSecret)
                ),
                as: XrayJSONValue.self
            )
        )
        guard case .object = value else {
            throw XrayError.bridgeFailed("the engine answered with a non-object instead of a configuration: the feed holds no convertible links")
        }
        return try EngineTransport.serialize(value)
    }

    internal static func links(from json: String) throws -> String {
        // Strict: no links is a broken answer, not an empty feed.
        let links = try EngineTransport.ask(
            .shareLinksFromConfig,
            payload: Xray.ConfigPayload(xrayJson: json),
            as: Xray.LinkList.self
        ).links
        guard !links.isEmpty else {
            throw XrayError.bridgeFailed("the engine answered without links: the configuration holds nothing exportable")
        }
        return links
    }

    internal static func check(json: String) throws {
        try EngineTransport.acknowledge(.checkConfig, payload: Xray.ConfigPayload(xrayJson: json))
    }

    /// Async variant of `check`: same envelope, no parked pool thread.
    internal static func checkAsync(json: String) async throws {
        try await EngineTransport.acknowledgeAsync(.checkConfig, payload: Xray.ConfigPayload(xrayJson: json))
    }

    internal static func decodeText(_ text: String, ageSecret: String?) throws -> String {
        // Trim first: pasted input carries stray newlines; armor is detected
        // by header and base64 loses nothing when trimmed.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return try EngineTransport.ask(
            .decodeSubscription,
            payload: Xray.TextSnapshot(text: trimmed, ageSecret: ageSecret),
            as: Xray.TextSnapshot.self
        ).text
    }
}

extension Xray {
    internal struct TextSnapshot: Codable, Sendable {
        let text: String
        let age: AgeSecret?

        init(text: String, ageSecret: String?) {
            self.text = text
            // Empty secret normalizes to nil, so the wire carries a real
            // secret or no `age` key, never whitespace.
            let trimmed = ageSecret?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.age = trimmed.flatMap { $0.isEmpty ? nil : AgeSecret(secretKey: $0) }
        }

        enum CodingKeys: String, CodingKey {
            case text
            case age
        }
    }

    internal struct AgeSecret: Codable, Sendable {
        let secretKey: String

        init(secretKey: String) {
            self.secretKey = secretKey
        }
    }

    internal struct LinkList: Decodable, Sendable {
        let links: String
    }
}
