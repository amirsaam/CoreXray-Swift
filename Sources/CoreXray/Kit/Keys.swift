import Foundation

// Age key pairs for encrypted subscription feeds.

/// Flavor of key pair. `hybrid` folds ML-KEM-768 over X25519.
public enum XrayAgeKeyPairKind: String, Codable, Sendable {
    case x25519
    case hybrid
}

/// A fresh Age key pair: the secret stays on this device.
public struct XrayAgeKeyPair: Decodable, Sendable {

    /// Starts with "AGE-SECRET-KEY-"; keep it out of logs.
    public let secretKey: String

    /// Starts with "age1"; publishable.
    public let publicKey: String?

    enum CodingKeys: String, CodingKey {
        case secretKey
        case publicKey
    }

}

extension Xray {

    /// Generates a key pair for Age-encrypted subscription exports.
    public func generateAgeKeyPair(kind: XrayAgeKeyPairKind = .x25519) throws -> XrayAgeKeyPair {
        try KeyCalls.newKeys(kind: kind)
    }
}
