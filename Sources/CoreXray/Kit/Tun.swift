import Foundation

// Device-wide capture through the engine TUN inbound. On macOS the engine
// creates the interface from `name`; on iOS/Android the provider passes its
// descriptor via `fileDescriptor`, written to `env` as `xray.tun.fd`.
// No port and no auth: traffic arrives as packets, not connections.

public struct XrayTunEntry: Sendable {
    /// Inbound tag routing rules match on. Defaults to "tunIn".
    public var tag: String

    /// Kept for the inbound shape only: the engine ignores `listen`
    /// (and any port) for `protocol: "tun"`. Packets arrive on the
    /// interface, not a socket. Defaults to 127.0.0.1.
    public var listen: String

    /// Interface name the engine creates (e.g. "utun10"). Nil leaves the
    /// default. Used only when the engine creates the interface (macOS);
    /// ignored when a descriptor is passed in.
    public var name: String?

    /// Interface MTU. Defaults to 1500.
    public var mtu: Int

    /// Address prefixes assigned to the interface. On macOS only IPv4 takes
    /// effect. Nil leaves addressing to the platform.
    public var gateway: [String]?

    /// Policy level for connections through this entry. Nil means 0.
    public var userLevel: Int?

    /// Prefixes the engine adds to the system routing table. Nil means you
    /// route manually.
    public var autoSystemRoutingTable: [String]?

    /// XrayDNS servers the engine puts on the interface. Nil leaves interface
    /// XrayDNS alone.
    public var dns: [String]?

    /// Physical interface Xray traffic binds to, so it never loops into the
    /// tunnel. "auto" lets the engine choose. Nil means the engine decides.
    /// A routing table without an explicit interface implies "auto", which
    /// the wire object makes explicit.
    public var autoOutboundsInterface: String?

    /// TUN file descriptor from the owning app or NetworkExtension
    /// (iOS/Android). Written to `env` as `xray.tun.fd`. Nil means the
    /// engine creates the interface itself (macOS).
    public var fileDescriptor: Int32?

    /// Carried verbatim; nil (the default) leaves the entry without
    /// its own sniffing, so it receives the session's through the
    /// normal pipeline.
    public var sniffing: XraySniffing?

    internal init(
        tag: String = "tunIn",
        listen: String = "127.0.0.1",
        name: String? = nil,
        mtu: Int = 1500,
        gateway: [String]? = nil,
        dns: [String]? = nil,
        userLevel: Int? = nil,
        autoSystemRoutingTable: [String]? = nil,
        autoOutboundsInterface: String? = nil,
        fileDescriptor: Int32? = nil,
        sniffing: XraySniffing? = nil
    ) {
        self.tag = tag
        self.listen = listen
        self.name = name
        self.mtu = mtu
        self.gateway = gateway
        self.dns = dns
        self.userLevel = userLevel
        self.autoSystemRoutingTable = autoSystemRoutingTable
        self.autoOutboundsInterface = autoOutboundsInterface
        self.fileDescriptor = fileDescriptor
        self.sniffing = sniffing
    }

    var wireObject: XrayJSONObject {
        var settings: XrayJSONObject = ["mtu": .int(mtu)]
        if let name {
            settings["name"] = .string(name)
        }
        if let gateway {
            settings["gateway"] = .array(gateway.map(XrayJSONValue.string))
        }
        if let dns {
            settings["dns"] = .array(dns.map(XrayJSONValue.string))
        }
        if let userLevel {
            settings["userLevel"] = .int(userLevel)
        }
        if let autoSystemRoutingTable {
            settings["autoSystemRoutingTable"] = .array(autoSystemRoutingTable.map(XrayJSONValue.string))
        }
        if let autoOutboundsInterface {
            settings["autoOutboundsInterface"] = .string(autoOutboundsInterface)
        } else if let autoSystemRoutingTable, !autoSystemRoutingTable.isEmpty {
            // Mirror of the engine's own default (`TunConfig.Build` in
            // Xray-core's infra/conf/tun.go): a routing table without an
            // explicit interface implies "auto", so the wire says what
            // the engine would do anyway. Without a table the engine
            // leaves the key unset. Forcing "auto" there breaks
            // descriptor hand-off, so this does not.
            settings["autoOutboundsInterface"] = .string("auto")
        }
        var entry: XrayJSONObject = [
            "tag": .string(tag),
            "protocol": .string("tun"),
            "listen": .string(listen),
            "settings": .object(settings),
        ]
        if let sniffing {
            entry["sniffing"] = .object(sniffing.wireObject)
        }
        return entry
    }

    /// Merges this entry descriptor into `env` as `xray.tun.fd`. An existing
    /// key wins and is never overwritten. Writes nothing without a
    /// descriptor; `ensureEnvFD` backstops descriptor-less documents.
    func applyEnvironment(to config: inout XrayJSONObject) {
        guard let fileDescriptor else { return }
        var env = config["env"]?.objectValue ?? [:]
        if env["xray.tun.fd"] == nil {
            env["xray.tun.fd"] = .string("\(fileDescriptor)")
        }
        config["env"] = .object(env)
    }

    /// True when a `tun` inbound exists but no descriptor is named in `env`.
    /// Non-string values count as named.
    static func missingEnvFD(in config: XrayJSONObject) -> Bool {
        guard case .array(let inbounds) = config["inbounds"],
              inbounds.contains(where: { $0.objectValue?["protocol"]?.stringValue == "tun" })
        else { return false }
        let env = config["env"]?.objectValue ?? [:]
        return env["xray.tun.fd"] == nil
    }

    /// Backstop for tun documents with no named descriptor: writes an
    /// explicitly empty `xray.tun.fd` so the engine clears a descriptor a
    /// previous TUN session left in its cached copy. Empty still counts as
    /// missing elsewhere.
    static func ensureEnvFD(in config: inout XrayJSONObject) {
        guard missingEnvFD(in: config) else { return }
        var env = config["env"]?.objectValue ?? [:]
        env["xray.tun.fd"] = .string("")
        config["env"] = .object(env)
    }

    /// Both spellings the engine's environment lookup accepts.
    static func clearStaleFileDescriptor() {
        unsetenv("xray.tun.fd")
        unsetenv("XRAY_TUN_FD")
    }
}

// Value factory for the TUN entry. Rejects a negative descriptor, a
// non-positive MTU, or an empty interface name at construction. Returned
// values stay mutable; re-check a changed descriptor before launch.
extension Xray {
    public func tun(
        tag: String = "tunIn",
        listen: String = "127.0.0.1",
        name: String? = nil,
        mtu: Int = 1500,
        gateway: [String]? = nil,
        dns: [String]? = nil,
        userLevel: Int? = nil,
        autoSystemRoutingTable: [String]? = nil,
        autoOutboundsInterface: String? = nil,
        fileDescriptor: Int32? = nil,
        sniffing: XraySniffing? = nil
    ) throws -> XrayTunEntry {
        if let fileDescriptor, fileDescriptor < 0 {
            throw XrayError.invalidInput("tun fileDescriptor must be non-negative, got \(fileDescriptor)")
        }
        if mtu <= 0 {
            throw XrayError.invalidInput("tun mtu must be positive, got \(mtu)")
        }
        if let autoOutboundsInterface, autoOutboundsInterface.isEmpty {
            throw XrayError.invalidInput("tun autoOutboundsInterface must be non-empty when set: \"\" means nothing to the engine, so leave it nil")
        }
        return XrayTunEntry(
            tag: tag, listen: listen, name: name, mtu: mtu, gateway: gateway,
            dns: dns, userLevel: userLevel, autoSystemRoutingTable: autoSystemRoutingTable,
            autoOutboundsInterface: autoOutboundsInterface,
            fileDescriptor: fileDescriptor, sniffing: sniffing
        )
    }
}

// The provider's utun descriptor, read off the packet flow.
extension Xray {
    /// Reads the utun file descriptor backing a packet tunnel provider
    /// flow, for handing to `tun(fileDescriptor:)`. Each hop is
    /// capability-checked, so a renamed key throws `.invalidInput` instead
    /// of tripping an Objective-C exception. No public API exposes this
    /// value; re-verify every iOS release.
    public func providerFileDescriptor(from packetFlow: NSObject) throws -> Int32 {
        guard packetFlow.responds(to: NSSelectorFromString("socket")),
              let socket = packetFlow.value(forKey: "socket") as? NSObject,
              socket.responds(to: NSSelectorFromString("fileDescriptor")),
              let raw = socket.value(forKey: "fileDescriptor") else {
            throw XrayError.invalidInput(
                "could not read the provider utun file descriptor: the flow object has no socket.fileDescriptor"
            )
        }
        let fd: Int32
        if let number = raw as? NSNumber {
            fd = number.int32Value
        } else if let direct = raw as? Int32 {
            fd = direct
        } else {
            throw XrayError.invalidInput(
                "the provider utun file descriptor has an unexpected type and cannot be handed to the engine"
            )
        }
        guard fd >= 0 else {
            throw XrayError.invalidInput("the provider utun file descriptor is negative (\(fd))")
        }
        return fd
    }
}
