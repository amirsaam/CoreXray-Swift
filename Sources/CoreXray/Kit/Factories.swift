import Foundation

// Starting points on the shared instance. They create the objects an app
// holds onto without spelling out constructors or the engine pipeline.
// Everything here returns before touching the engine except
// `validate`, which only checks.

extension Xray {
    /// A session for the app lifetime. Owns the launch lifecycle with an
    /// optional log sink. The sink is escaping and passed trailing:
    ///
    /// ```swift
    /// let session = Xray.shared.newSession { print("[xray]", $0) }
    /// ```
    public func newSession(_ logger: ((String) -> Void)? = nil) -> XraySession {
        XraySession(logger: logger)
    }

    /// Builds a runnable configuration with session defaults applied. No
    /// session needed when only the document is wanted.
    public func configuration(
        _ source: XrayConfigSource,
        options: XraySessionOptions? = nil
    ) throws -> XrayConfig {
        try XraySession().build(source, options: options ?? XraySessionOptions())
    }

    /// Checks a source the way `start` would, without starting. Throws the
    /// engine parser complaint.
    public func validate(
        _ source: XrayConfigSource,
        options: XraySessionOptions? = nil
    ) throws {
        try XraySession().validate(source, options: options ?? XraySessionOptions())
    }

    /// Starts an assembly from share links or one outbound object. Tune the
    /// returned assembly before calling `assemble()`. Full documents are
    /// rejected; pass them through `configuration(.json(...))`.
    public func assembler(_ source: XrayAssemblySource) -> XrayAssembly {
        XrayAssembly(source: source)
    }

    /// Builds a runnable proxy document in one call, with no struct
    /// construction. A socks inbound on `socksPort` and the DNS relay ship
    /// by default; pass nil or `dnsRelay: false` to drop them. Set
    /// `httpPort` to add an HTTP inbound. For TUN, observatory, or patches,
    /// use `assembler(_:)`.
    public func proxyConfiguration(
        _ source: XrayAssemblySource,
        remarks: String? = nil,
        socksPort: Int? = 10808,
        httpPort: Int? = nil,
        dnsRelay: Bool = true,
        routing: XrayRouting? = nil,
        dns: XrayDNS? = nil,
        log: XrayLog? = nil,
        credentials: XrayCredentials? = nil,
        environment: [String: String]? = nil,
        geoCheck: Bool = true,
        diagnostics: ((String) -> Void)? = nil
    ) throws -> XrayConfig {
        if let socksPort { try Self.validPort(socksPort, name: "socks") }
        if let httpPort { try Self.validPort(httpPort, name: "http") }
        var assembly = XrayAssembly(source: source)
        assembly.remarks = remarks
        assembly.socks = socksPort.map { XrayAssemblySocksEntry(port: $0) }
        assembly.http = httpPort.map { XrayAssemblyHttpEntry(port: $0) }
        if !dnsRelay { assembly.dnsRelay = nil }
        assembly.routing = routing
        assembly.dns = dns
        assembly.log = log
        assembly.credentials = credentials
        assembly.environment = environment
        assembly.geoCheck = geoCheck
        assembly.diagnostics = diagnostics
        return try assembly.assemble()
    }
}

// Shared validation for factory-built values.
extension Xray {
    internal static func validPort(_ port: Int, name: String) throws {
        guard (1 ... 65_535).contains(port) else {
            throw XrayError.invalidInput("\(name) port must be 1-65535, got \(port)")
        }
    }
}
