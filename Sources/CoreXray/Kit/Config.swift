import Foundation

// A complete Xray configuration as it travels: JSON text you already have, or
// the output of share-link conversion. A pure value; running it belongs to
// `XraySession`, which is the single owner of engine side effects.

/// What a session can start from: JSON you already have, or share
/// links that still need converting.
public enum XrayConfigSource: Sendable {
    /// Complete Xray JSON configuration text.
    case json(String)

    /// Proxy share links; converted through the engine first.
    case shareLinks(String)
}

/// A complete Xray configuration as it travels: JSON text you already
/// have, or the output of share-link conversion. A pure value; running
/// it belongs to `XraySession`, the single owner of engine side effects.
public struct XrayConfig: Sendable {
    /// The configuration as JSON text, ready to hand to a session (or to
    /// persist or edit between calls).
    public var json: String

    /// Builds a configuration from raw Xray JSON text. No validation
    /// happens here; call `validate()` to have the engine confirm it
    /// parses and builds. Public so test fakes can vend canned documents
    /// through the protocol without a throwaway session.
    public init(json: String) {
        self.json = json
    }

    /// Builds a configuration from proxy share links: one `vless://`,
    /// `trojan://`, `ss://`, or `socks://` link, many newline-separated,
    /// a base64 blob of those, or an Age-encrypted export (with
    /// `ageSecret`). Verified against the bundled engine: `vmess://`,
    /// `hysteria2://`, `wireguard://`, and `{"outbounds":[...]}` JSON
    /// blobs are dropped by its converter, so a feed of only those
    /// throws `XrayError` ("no valid outbound found"). Entries the
    /// engine cannot build are dropped; if nothing survives, throws.
    internal init(shareLinks: String, ageSecret: String? = nil) throws {
        self.json = try ConfigCalls.convert(shareLinks: shareLinks, ageSecret: ageSecret)
    }

    /// Turns this configuration back into proxy share links,
    /// newline-separated, one link per routable outbound.
    public func shareLinks() throws -> String {
        try ConfigCalls.links(from: json)
    }

    /// Validates this configuration with the engine without starting
    /// anything. The thrown `XrayError` carries the engine's parser
    /// complaint. It rejects bad user input without launching.
    /// The check runs inside the engine, so it needs the engine
    /// stopped. While running, use `validateOffline()` instead. The
    /// launch-time geo gate also runs first, so a document whose
    /// `geosite:`/`geoip:` files are missing fails here the same way it
    /// would fail at `start`, instead of validating green and then
    /// refusing to launch.
    ///
    /// The engine check runs against an env-less copy of the document:
    /// the engine applies document `env` to the process on check and
    /// never clears it, so sending the full text would contaminate the
    /// process (and a later launch) with this document's variables. The
    /// verdict is identical; only the side effect is skipped. The geo
    /// gate above already ran on the full document, including its env.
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

    /// Async variant of `validate()`: same geo gate plus the same engine
    /// check, but the lane wait suspends instead of parking a pool thread.
    /// Like the sync variant it checks an env-less copy (see above).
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

    /// Checks the document's structure without touching the engine, so
    /// it works while the engine runs. Verifies the text parses to a
    /// JSON object, and that every inbound and outbound carries the
    /// non-empty `protocol` the engine requires. `tag` is intentionally
    /// not required: untagged entries launch fine (the engine invents an
    /// identity), and demanding one would reject documents the engine
    /// accepts. Unknown top-level sections are ignored, exactly like the
    /// engine ignores them (verified against the bundled core): only
    /// shape is checked here, never vocabulary. The `reverse` section is
    /// the one exception: the engine removed the legacy reverse portal
    /// and rejects the section outright, so this check rejects it too
    /// instead of green-lighting a document the engine refuses.
    /// Semantics, unknown protocols and bad addresses still need the
    /// engine's own `validate()`.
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

    /// Shape-checks a decoded document: entry arrays where the engine
    /// reads arrays, and a non-empty `protocol` on every inbound and
    /// outbound entry. Unknown top-level sections are ignored on purpose
    /// (see `validateOffline`); `reverse` is rejected because the engine
    /// errors on it explicitly instead of ignoring it.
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

    /// Unwraps a provider's Age-encrypted subscription export: text
    /// starting with the Age armor header is decrypted with `ageSecret`,
    /// and any other text comes back unchanged. It does not parse links
    /// and does not base64-decode. The result goes to
    /// `XrayConfig(shareLinks:ageSecret:)`, which accepts a single link,
    /// many newline-separated links, or a base64 blob of those. It does
    /// not accept `{"outbounds":[...]}` JSON blobs: the engine's
    /// converter drops those, so full documents go to
    /// `Xray.shared.configuration(.json(...))` instead.
    public func decodeSubscription(_ text: String, ageSecret: String? = nil) throws -> String {
        try ConfigCalls.decodeText(text, ageSecret: ageSecret)
    }
}
