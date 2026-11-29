import Foundation

// The dns and fakedns sections: where names resolve. Servers accept a bare
// address string (which may carry its own port, as in `"1.1.1.1:53"` or a
// DoH URL), or an address scoped to domains. Per-server ports beyond the
// address string, and array-form `hosts` values, belong in raw JSON.

/// How the engine resolves when both A and AAAA exist.
public enum XrayDNSQueryStrategy: String, Sendable {
    case useIP = "UseIP"
    case useIPv4 = "UseIPv4"
    case useIPv6 = "UseIPv6"
}

/// One dns server entry: a bare address (which may carry its own port,
/// e.g. `"1.1.1.1:53"`) or an address scoped to the domains it serves.
/// No separate port field; put a non-default port in the address string.
public enum XrayDNSServer: Sendable {
    case plain(String)
    case detailed(address: String, domains: [String])

    var wireValue: XrayJSONValue {
        switch self {
        case .plain(let address):
            return .string(address)
        case .detailed(let address, let domains):
            var entry: XrayJSONObject = ["address": .string(address)]
            if !domains.isEmpty {
                entry["domains"] = .array(domains.map(XrayJSONValue.string))
            }
            return .object(entry)
        }
    }
}

/// A `dns` section, written verbatim. Replaces any dns section already in
/// the document.
///
/// ```swift
/// Xray.shared.dns(
///     hosts: ["geosite:malware": "127.0.0.1"],
///     queryStrategy: .useIPv4,
///     servers: [
///         .detailed(address: "fakedns", domains: ["geosite:category-ir"]),
///         .plain("https://dns.google/dns-query"),
///     ]
/// )
/// ```
///
/// `hosts` maps one name to one address. Array-form host values belong in
/// raw JSON.
public struct XrayDNS: Sendable {

    /// Static overrides: hostname (or `geosite:` category) to IP.
    public var hosts: [String: String]
    public var queryStrategy: XrayDNSQueryStrategy?
    public var servers: [XrayDNSServer]

    internal init(
        hosts: [String: String] = [:],
        queryStrategy: XrayDNSQueryStrategy? = nil,
        servers: [XrayDNSServer] = []
    ) {
        self.hosts = hosts
        self.queryStrategy = queryStrategy
        self.servers = servers
    }

    var wireObject: XrayJSONObject {
        var section: XrayJSONObject = [:]
        if !hosts.isEmpty {
            section["hosts"] = .object(
                Dictionary(uniqueKeysWithValues: hosts.map { ($0.key, XrayJSONValue.string($0.value)) })
            )
        }
        if let queryStrategy {
            section["queryStrategy"] = .string(queryStrategy.rawValue)
        }
        if !servers.isEmpty {
            section["servers"] = .array(servers.map { $0.wireValue })
        }
        return section
    }
}

/// One `fakedns` pool entry, written verbatim inside the `fakedns` array.
/// Replaces any fakedns section already in the document. `poolSize` counts
/// addresses and must fit inside `ipPool`; oversize pools fail at launch.
public struct XrayFakeDNS: Sendable {
    public var ipPool: String
    public var poolSize: Int

    internal init(ipPool: String, poolSize: Int) {
        self.ipPool = ipPool
        self.poolSize = poolSize
    }

    var wireObject: XrayJSONObject {
        ["ipPool": .string(ipPool), "poolSize": .int(poolSize)]
    }
}

// Value factories for the XrayDNS section and fake-XrayDNS pools.
extension Xray {
    public func dns(
        hosts: [String: String] = [:],
        queryStrategy: XrayDNSQueryStrategy? = nil,
        servers: [XrayDNSServer] = []
    ) -> XrayDNS {
        XrayDNS(hosts: hosts, queryStrategy: queryStrategy, servers: servers)
    }

    /// One fake-DNS pool. Throws on non-positive `poolSize`. The CIDR shape
    /// of `ipPool` is unchecked until launch.
    public func fakeDNS(ipPool: String, poolSize: Int) throws -> XrayFakeDNS {
        guard poolSize > 0 else {
            throw XrayError.invalidInput("fakeDNS poolSize must be positive, got \(poolSize): the pool sizes addresses, so zero holds nothing to resolve")
        }
        return XrayFakeDNS(ipPool: ipPool, poolSize: poolSize)
    }
}
