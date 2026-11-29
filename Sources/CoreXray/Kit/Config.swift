import Foundation

// Complete Xray configuration as it travels: JSON text or share-link
// conversion output. Pure value; running belongs to `XraySession`.

/// What a session can start from: JSON you already have, or share
/// links that still need converting.
public enum XrayConfigSource: Sendable {
    /// Complete Xray JSON configuration text.
    case json(String)

    /// Proxy share links; converted through the engine first.
    case shareLinks(String)
}

/// A complete Xray configuration as it travels: JSON text or share-link
/// conversion output. Pure value; running belongs to `XraySession`.
public struct XrayConfig: Sendable {
    /// The configuration as JSON text, ready to hand to a session (or to
    /// persist or edit between calls).
    public var json: String

    /// Builds a configuration from raw Xray JSON text. No validation here;
    /// call `validate()` to have the engine check it.
    public init(json: String) {
        self.json = json
    }

    /// Builds a configuration from proxy share links: one `vless://`,
    /// `trojan://`, `ss://`, `socks://`, or `hysteria2://` link, many
    /// newline-separated, a base64 blob of those, or an Age-encrypted
    /// export (with `ageSecret`). The engine drops `vmess://`,
    /// `wireguard://`, and `{"outbounds":[...]}` JSON blobs, so a feed of
    /// only those throws `XrayError` with no surviving outbound.
    internal init(shareLinks: String, ageSecret: String? = nil) throws {
        self.json = try ConfigCalls.convert(shareLinks: shareLinks, ageSecret: ageSecret)
    }

    /// Turns this configuration back into proxy share links,
    /// newline-separated, one link per routable outbound.
    public func shareLinks() throws -> String {
        try ConfigCalls.links(from: json)
    }

    /// Validates with the engine without starting. Requires the engine
    /// stopped; use `validateOffline()` while running. Runs the geo gate
    /// first, then checks an env-less copy so document `env` does not leak
    /// into the process. Throws the engine parser complaint as `XrayError`.
    public func validate() throws {
        if let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(XrayJSONValue.self, from: data),
           case .object(let dict) = decoded {
            try XrayGeoAssets.check(referenced: XrayGeoAssets.referenced(in: dict), env: dict["env"]?.objectValue)
            try XrayGeoAssets.check(externalFiles: XrayGeoAssets.referencedExternalFiles(in: dict), env: dict["env"]?.objectValue)
            var bare = dict
            bare["env"] = nil
            try ConfigCalls.check(json: try EngineTransport.serialize(.object(bare)))
            return
        }
        try ConfigCalls.check(json: json)
    }

    /// Async variant of `validate()`: same geo gate and env-less check.
    /// The lane wait suspends instead of parking a pool thread.
    internal func validateAsync() async throws {
        if let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(XrayJSONValue.self, from: data),
           case .object(let dict) = decoded {
            try XrayGeoAssets.check(referenced: XrayGeoAssets.referenced(in: dict), env: dict["env"]?.objectValue)
            try XrayGeoAssets.check(externalFiles: XrayGeoAssets.referencedExternalFiles(in: dict), env: dict["env"]?.objectValue)
            var bare = dict
            bare["env"] = nil
            try await ConfigCalls.checkAsync(json: try EngineTransport.serialize(.object(bare)))
            return
        }
        try await ConfigCalls.checkAsync(json: json)
    }

    /// Checks structure without touching the engine, so it works while the
    /// engine runs. Requires a JSON object with non-empty `protocol` on
    /// every inbound and outbound. `tag` is not required; unknown top-level
    /// sections are ignored; `reverse` is rejected because the engine
    /// rejects it. Semantics still need `validate()`.
    public func validateOffline() throws {
        let decoded: XrayJSONValue
        do {
            decoded = try JSONDecoder().decode(XrayJSONValue.self, from: Data(json.utf8))
        } catch {
            throw XrayError.invalidInput("the configuration is not valid JSON: \(error.localizedDescription)")
        }
        guard case .object(let dict) = decoded else {
            throw XrayError.invalidInput("the configuration must be a JSON object holding Xray sections")
        }
        try Self.checkStructure(of: dict)
    }

    // MARK: - Offline structure gate

    /// Shape-checks a decoded document: entry arrays where the engine reads
    /// arrays, non-empty `protocol` on every entry. Ignores unknown sections;
    /// rejects `reverse` because the engine rejects it.
    private static func checkStructure(of dict: XrayJSONObject) throws {
        if dict["reverse"] != nil {
            throw XrayError.invalidInput(
                "the 'reverse' section was removed upstream (migrated to VLESS Reverse Proxy): the engine rejects it, so this document cannot launch as written"
            )
        }
        for section in ["inbounds", "outbounds"] {
            guard let raw = dict[section] else { continue }
            guard let entries = raw.arrayValue else {
                throw XrayError.invalidInput("the '\(section)' section must be an array: the engine reads no other shape, so a lone object would fail at launch, not just here")
            }
            for (index, entry) in entries.enumerated() {
                guard case .object(let fields) = entry else {
                    throw XrayError.invalidInput("the \(section) entry at index \(index) must be a JSON object")
                }
                guard case .string(let value) = fields["protocol"], !value.isEmpty else {
                    throw XrayError.invalidInput(
                        "the \(section) entry at index \(index) is missing its 'protocol'"
                    )
                }
            }
        }
    }

}

extension Xray {

    /// Unwraps an Age-encrypted subscription export: armor-header text is
    /// decrypted with `ageSecret`, other text returns unchanged. Does not
    /// parse links or base64-decode. The result fits
    /// `XrayConfig(shareLinks:ageSecret:)`; full `{"outbounds":[...]}`
    /// documents go to `Xray.shared.configuration(.json(...))` instead.
    public func decodeSubscription(_ text: String, ageSecret: String? = nil) throws -> String {
        try ConfigCalls.decodeText(text, ageSecret: ageSecret)
    }
}
