import XCTest
@testable import CoreXray

// Session assembly and launch: sniffing, transforms, logging, TUN
// entries and descriptor backstop. Share-link conversion needs no engine.

final class SessionTests: XCTestCase {
    private let minimalJSON = """
    {"log":{"loglevel":"warning"},"inbounds":[{"tag":"socks-in","protocol":"socks","listen":"127.0.0.1","port":1080}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
    """

    override func tearDown() {
        try? Xray.shared.stop()
        unsetenv("xray.tun.fd")
        unsetenv("XRAY_TUN_FD")
        super.tearDown()
    }

    private func decoded(_ json: String) throws -> XrayJSONValue {
        try JSONDecoder().decode(XrayJSONValue.self, from: Data(json.utf8))
    }

    // TUN wire tests read `.first` of inbounds, so they build on a document
    // with no inbounds of its own; the tun entry is the only one present.
    private let bareJSON = #"{"log":{"loglevel":"warning"},"inbounds":[],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#

    func testBuildFromJSONKeepsContent() throws {
        let session = XraySession()
        let config = try session.build(.json(minimalJSON))
        XCTAssertTrue(config.json.contains("socks-in"))
    }

    func testBuildRejectsNonObject() throws {
        let session = XraySession()
        do {
            _ = try session.build(.json("[1,2,3]"))
            XCTFail("expected an error")
        } catch let error as XrayError {
            guard case .invalidInput = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
        }
    }

    func testSniffingInjectedIntoBareInbounds() throws {
        let session = XraySession()
        let config = try session.build(
            .json(minimalJSON),
            options: .init(sniffing: XraySniffing(destOverride: ["http", "tls"]))
        )
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        XCTAssertEqual(value["inbounds"]?[0]?["sniffing"]?["enabled"], .bool(true))
        XCTAssertEqual(value["inbounds"]?[0]?["sniffing"]?["destOverride"], .array([.string("http"), .string("tls")]))
    }

    func testSniffingRespectsExistingSettings() throws {
        let withSniffing = """
        {"inbounds":[{"tag":"in","protocol":"socks","sniffing":{"enabled":false}}],"outbounds":[]}
        """
        let session = XraySession()
        let config = try session.build(
            .json(withSniffing),
            options: .init(sniffing: XraySniffing(enabled: true))
        )
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        XCTAssertEqual(value["inbounds"]?[0]?["sniffing"]?["enabled"], .bool(false))
    }

    func testTransformGetsLastWord() throws {
        let session = XraySession()
        let config = try session.build(
            .json(minimalJSON),
            options: .init(transform: { $0["log"] = ["loglevel": "error"] })
        )
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        XCTAssertEqual(value["log"]?["loglevel"], .string("error"))
    }

    func testBuildDoesNotStartEngine() throws {
        try Xray.shared.stop()
        let session = XraySession()
        _ = try session.build(.json(minimalJSON))
        XCTAssertFalse(try session.isRunning())
    }

    func testLoggerSeesBuild() throws {
        var notes: [String] = []
        let session = XraySession(logger: { notes.append($0) })
        _ = try session.build(.json(minimalJSON))
        XCTAssertFalse(notes.isEmpty)
        XCTAssertTrue(notes.joined().contains("assembled"))
    }

    func testShareLinkInputBuildsWithoutLaunching() throws {
        try Xray.shared.stop()
        let session = XraySession()
        let link = "vless://12345678-abcd-abcd-abcd-123456789abc@example.com:443?type=tcp&security=tls&encryption=none&sni=example.com#Node"
        let config = try session.build(.shareLinks(link))
        XCTAssertTrue(config.json.contains("outbounds"))
        XCTAssertFalse(try session.isRunning())
    }

    func testStartStopLifecycle() throws {
        let session = XraySession()
        try session.start(rawJSON: """
        {"log":{"loglevel":"warning"},"inbounds":[],"outbounds":[{"protocol":"freedom","tag":"direct"}]}
        """)
        XCTAssertTrue(try session.isRunning())
        try session.stop()
        XCTAssertFalse(try session.isRunning())
    }

    func testCredentialsGuardSocksInbound() throws {
        let session = XraySession()
        let config = try session.build(
            .json(minimalJSON),
            options: .init(credentials: XrayCredentials(username: "tun-user", password: "s3cret"))
        )
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        let settings = value["inbounds"]?[0]?["settings"]
        XCTAssertEqual(settings?["auth"], .string("password"))
        XCTAssertEqual(settings?["users"]?[0]?["user"], .string("tun-user"))
        XCTAssertEqual(settings?["users"]?[0]?["pass"], .string("s3cret"))
    }

    func testCredentialsWithoutSocksInboundThrow() throws {
        let session = XraySession()
        do {
            _ = try session.build(
                .json(#"{"inbounds":[],"outbounds":[{"protocol":"freedom"}]}"#),
                options: .init(credentials: XrayCredentials(username: "u", password: "p"))
            )
            XCTFail("expected an error")
        } catch let error as XrayError {
            guard case .invalidInput = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
        }
    }

    func testTunBuildAddsRealInboundWithoutLaunching() throws {
        try Xray.shared.stop()
        let session = XraySession()
        let config = try session.build(
            .json(minimalJSON),
            options: .init(tun: XrayTunEntry(
                gateway: ["198.18.0.1/15"],
                autoSystemRoutingTable: ["0.0.0.0/0"],
                autoOutboundsInterface: "auto"
            ))
        )
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        let entry: XrayJSONValue = value["inbounds"]?.arrayValue?.first {
            $0["tag"]?.stringValue == "tunIn"
        } ?? .null
        XCTAssertEqual(entry["protocol"], .string("tun"))
        XCTAssertNil(entry["port"])
        XCTAssertEqual(entry["listen"], .string("127.0.0.1"))
        XCTAssertEqual(entry["settings"]?["mtu"], .int(1500))
        XCTAssertEqual(entry["settings"]?["gateway"], .array([.string("198.18.0.1/15")]))
        XCTAssertEqual(entry["settings"]?["autoSystemRoutingTable"], .array([.string("0.0.0.0/0")]))
        XCTAssertEqual(entry["settings"]?["autoOutboundsInterface"], .string("auto"))
        XCTAssertFalse(try session.isRunning())
    }

    func testTunEntryDefaultsAreMinimal() throws {
        let session = XraySession()
        let config = try session.build(.json(minimalJSON), options: .init(tun: XrayTunEntry()))
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        let entry: XrayJSONValue = value["inbounds"]?.arrayValue?.first {
            $0["tag"]?.stringValue == "tunIn"
        } ?? .null
        XCTAssertEqual(entry["settings"], .object(["mtu": .int(1500)]))
        // Default entries carry no sniffing when session sniffing is also nil.
        XCTAssertNil(entry["sniffing"])
        // No descriptor, so the document carries an empty fd to overwrite a
        // stale cached descriptor. Empty counts as missing elsewhere; proxy
        // documents without tun carry no env.
        XCTAssertEqual(value["env"], .object(["xray.tun.fd": .string("")]))
    }

    func testTunFullSettingsSerializeVerbatim() throws {
        let session = XraySession()
        let config = try session.build(
            .json(minimalJSON),
            options: .init(tun: XrayTunEntry(
                tag: "vpn",
                name: "utun10",
                mtu: 9000,
                gateway: ["10.0.0.1/16", "fc00::1/64"],
                userLevel: 8,
                autoSystemRoutingTable: ["0.0.0.0/0", "::/0"],
                autoOutboundsInterface: "en0"
            ))
        )
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        let settings: XrayJSONValue = value["inbounds"]?.arrayValue?.first {
            $0["tag"]?.stringValue == "vpn"
        }?["settings"] ?? .null
        XCTAssertEqual(settings["name"], .string("utun10"))
        XCTAssertEqual(settings["mtu"], .int(9000))
        XCTAssertEqual(settings["gateway"], .array([.string("10.0.0.1/16"), .string("fc00::1/64")]))
        XCTAssertEqual(settings["userLevel"], .int(8))
        XCTAssertEqual(settings["autoSystemRoutingTable"], .array([.string("0.0.0.0/0"), .string("::/0")]))
        XCTAssertEqual(settings["autoOutboundsInterface"], .string("en0"))
    }

    func testTunFileDescriptorMergesIntoEnv() throws {
        let session = XraySession()
        let config = try session.build(
            .json(#"{"env":{"existing":"kept"},"inbounds":[],"outbounds":[]}"#),
            options: .init(tun: XrayTunEntry(fileDescriptor: 7))
        )
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        XCTAssertEqual(value["env"]?["xray.tun.fd"], .string("7"))
        XCTAssertEqual(value["env"]?["existing"], .string("kept"))
    }

    func testTunWithoutDescriptorClearsAtLaunch() async throws {
        // Launch clears stale descriptors; build alone leaves process env alone.
        // The override stands in for the bridge: no engine runs.
        setenv("xray.tun.fd", "99", 1)
        setenv("XRAY_TUN_FD", "99", 1)
        defer {
            unsetenv("xray.tun.fd")
            unsetenv("XRAY_TUN_FD")
        }
        let session = XraySession()
        _ = try session.build(.json(minimalJSON), options: .init(tun: XrayTunEntry()))
        XCTAssertEqual(String(cString: getenv("xray.tun.fd")), "99")
        XCTAssertEqual(String(cString: getenv("XRAY_TUN_FD")), "99")
        session.launchOverride = { _ in }
        defer { session.launchOverride = nil }
        try await session.start(
            .json(minimalJSON), options: .init(tun: XrayTunEntry()), deadline: 10
        )
        XCTAssertNil(getenv("xray.tun.fd"))
        XCTAssertNil(getenv("XRAY_TUN_FD"))
    }

    func testEnvironmentMergesIntoDocumentEnv() throws {
        let session = XraySession()
        let config = try session.build(
            .json(#"{"env":{"existing":"kept"},"inbounds":[],"outbounds":[]}"#),
            options: .init(environment: ["xray.location.asset": "/var/db/geo"])
        )
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        XCTAssertEqual(value["env"]?["xray.location.asset"], .string("/var/db/geo"))
        XCTAssertEqual(value["env"]?["existing"], .string("kept"))
    }

    func testEnvironmentDoesNotOverwriteDocumentEnv() throws {
        let session = XraySession()
        let config = try session.build(
            .json(#"{"env":{"xray.location.asset":"/document/path"},"inbounds":[],"outbounds":[]}"#),
            options: .init(environment: ["xray.location.asset": "/options/path"])
        )
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        XCTAssertEqual(value["env"]?["xray.location.asset"], .string("/document/path"))
    }

    func testTunCredentialsLeaveTunInboundAlone() throws {
        let session = XraySession()
        let config = try session.build(
            .json(minimalJSON),
            options: .init(
                credentials: XrayCredentials(username: "app-user", password: "s3cret"),
                tun: XrayTunEntry()
            )
        )
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        // The SOCKS entry is guarded...
        XCTAssertEqual(value["inbounds"]?[0]?["settings"]?["auth"], .string("password"))
        // ...the TUN entry carries no auth at all.
        let tun: XrayJSONValue = value["inbounds"]?.arrayValue?.first {
            $0["tag"]?.stringValue == "tunIn"
        } ?? .null
        XCTAssertNil(tun["settings"]?["auth"])
    }

    func testTunValidatePassesAgainstEngine() throws {
        // Proves the shipped stock engine resolves "protocol": "tun":
        // validate constructs the full instance without starting it.
        let session = XraySession()
        try session.validate(.json(minimalJSON), options: .init(tun: XrayTunEntry(
            gateway: ["198.18.0.1/15"],
            autoSystemRoutingTable: ["0.0.0.0/0"]
        )))
    }

    func testNilTunEntryMeansProxyMode() throws {
        let session = XraySession()
        let config = try session.build(.json(minimalJSON))
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        let tags = value["inbounds"]?.arrayValue?.compactMap { $0["tag"]?.stringValue } ?? []
        XCTAssertFalse(tags.contains("tunIn"))
        XCTAssertNil(value["env"])
    }

    // MARK: - Live TUN file-descriptor hand-off

    func testTunLaunchesWithHandedOffDescriptor() throws {
        // Pipe read end stands in for a utun descriptor; launch must adopt it
        // instead of creating an interface. Unprivileged utun creation fails,
        // which is why descriptors are handed over.
        try Xray.shared.stop()
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else {
            throw XrayError.bridgeFailed("pipe for descriptor hand-off failed")
        }
        defer {
            close(fds[0])
            close(fds[1])
        }
        let session = XraySession()
        try session.start(
            .json(#"{"log":{"loglevel":"warning"},"inbounds":[],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#),
            options: .init(tun: XrayTunEntry(fileDescriptor: fds[0]))
        )
        XCTAssertTrue(try session.isRunning())
        try session.stop()
        XCTAssertFalse(try session.isRunning())
    }

    // MARK: - TUN descriptor backstop

    private var tunDocWithoutEnv: String {
        #"{"log":{"loglevel":"warning"},"inbounds":[{"tag":"tunIn","protocol":"tun","listen":"127.0.0.1","settings":{"mtu":1500}}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
    }

    func testRawTunDocumentWithoutEnvGainsEmptyFD() throws {
        let session = Xray.shared.newSession()
        let prepared = session.prepareDirectJSON(tunDocWithoutEnv)
        let env = try decoded(prepared).objectValue?["env"]?.objectValue
        XCTAssertEqual(env?["xray.tun.fd"], .string(""))
    }

    func testRawTunDocumentWithDescriptorLaunchesUntouched() throws {
        let doc = #"{"log":{"loglevel":"warning"},"env":{"xray.tun.fd":"7"},"inbounds":[{"tag":"tunIn","protocol":"tun","listen":"127.0.0.1","settings":{"mtu":1500}}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        let session = Xray.shared.newSession()
        XCTAssertEqual(
            session.prepareDirectJSON(doc), doc,
            "a named descriptor must pass through byte-identical"
        )
        XCTAssertEqual(
            session.prepareDirectJSON(minimalJSON), minimalJSON,
            "a document without tun must pass through byte-identical"
        )
    }

    func testBuildHandTunWithoutOptionsGainsEmptyFD() throws {
        let config = try Xray.shared.newSession().build(.json(tunDocWithoutEnv))
        let env = try decoded(config.json).objectValue?["env"]?.objectValue
        XCTAssertEqual(env?["xray.tun.fd"], .string(""))
    }

    func testUppercaseOnlyFDNotShadowedByBuild() throws {
        let doc = #"{"log":{"loglevel":"warning"},"env":{"XRAY_TUN_FD":"7"},"inbounds":[{"tag":"tunIn","protocol":"tun","listen":"127.0.0.1","settings":{"mtu":1500}}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        let config = try Xray.shared.newSession().build(.json(doc))
        let env = try decoded(config.json).objectValue?["env"]?.objectValue
        XCTAssertNil(
            env?["xray.tun.fd"],
            "an uppercase-only descriptor must not gain an empty canonical key that shadows it"
        )
        XCTAssertEqual(env?["XRAY_TUN_FD"], .string("7"))
    }

    func testPrepareDirectJSONPreservesUppercaseFD() throws {
        let doc = #"{"log":{"loglevel":"warning"},"env":{"XRAY_TUN_FD":"7"},"inbounds":[{"tag":"tunIn","protocol":"tun","listen":"127.0.0.1","settings":{"mtu":1500}}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        XCTAssertEqual(
            Xray.shared.newSession().prepareDirectJSON(doc), doc,
            "an uppercase-only descriptor must pass through byte-identical"
        )
    }

    // MARK: - TUN entry wire format

    func testTunFDEmitsAutoInterface() throws {
        // Engine implies "auto" for a routing table without an explicit
        // interface; the wire states it outright.
        let tun = try Xray.shared.tun(
            autoSystemRoutingTable: ["0.0.0.0/0"], fileDescriptor: 7
        )
        let config = try Xray.shared.newSession().build(
            .json(bareJSON), options: Xray.shared.options(tun: tun)
        )
        let entry = try decoded(config.json)["inbounds"]?.arrayValue?.first
        XCTAssertEqual(entry?["tag"], .string("tunIn"))
        XCTAssertEqual(entry?["settings"]?["autoOutboundsInterface"], .string("auto"))
    }

    func testTunFDWithoutTableWritesNoAutoInterface() throws {
        // Without a table the key stays unset; forcing "auto" would break
        // descriptor hand-off.
        let tun = try Xray.shared.tun(fileDescriptor: 7)
        let config = try Xray.shared.newSession().build(
            .json(bareJSON), options: Xray.shared.options(tun: tun)
        )
        let entry = try decoded(config.json)["inbounds"]?.arrayValue?.first
        XCTAssertNil(entry?["settings"]?["autoOutboundsInterface"])
    }

    func testTunWithoutFDWritesNoAutoInterface() throws {
        let tun = try Xray.shared.tun()
        let config = try Xray.shared.newSession().build(
            .json(bareJSON), options: Xray.shared.options(tun: tun)
        )
        let entry = try decoded(config.json)["inbounds"]?.arrayValue?.first
        XCTAssertNil(entry?["settings"]?["autoOutboundsInterface"])
    }

    func testTunDNSServersSerialize() throws {
        let tun = try Xray.shared.tun(dns: ["1.1.1.1", "8.8.8.8"])
        let config = try Xray.shared.newSession().build(
            .json(bareJSON), options: Xray.shared.options(tun: tun)
        )
        let entry = try decoded(config.json)["inbounds"]?.arrayValue?.first
        XCTAssertEqual(
            entry?["settings"]?["dns"],
            .array([.string("1.1.1.1"), .string("8.8.8.8")])
        )
    }

    // MARK: - Config launch overloads

    func testStartConfigWithOptionsAndDeadline() async throws {
        let config = try Xray.shared.configuration(.json(minimalJSON))
        let session = Xray.shared.newSession()
        try await session.start(config, options: Xray.shared.options(), deadline: 30)
        XCTAssertTrue(try session.isRunning())
        try session.stop()
    }
}
