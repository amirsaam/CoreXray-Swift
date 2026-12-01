import XCTest
@testable import CoreXray

// Routing assembly: wire format, proxy tags, DNS-relay routes, validation.

final class RoutingTests: XCTestCase {
    private let shared = Xray.shared
    private let minimalJSON = """
    {"log":{"loglevel":"warning"},"inbounds":[{"tag":"socks-in","protocol":"socks","listen":"127.0.0.1","port":1080}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
    """

    private func decoded(_ json: String) throws -> XrayJSONValue {
        try JSONDecoder().decode(XrayJSONValue.self, from: Data(json.utf8))
    }

    // MARK: - Wire format and final rule

    func testVerbatimRoutingWrittenAsIs() throws {
        let session = XraySession()
        let routing = XrayRouting(
            domainStrategy: .ipIfNonMatch,
            rules: [
                .init(
                    domains: ["geosite:ads", "full:tracker.example.com"],
                    destination: .custom("proxy")
                ),
                .init(
                    ips: ["geoip:private", "192.168.0.0/16"],
                    port: "80,443",
                    network: "tcp",
                    protocols: ["http", "tls"],
                    inboundTags: ["tunIn"],
                    destination: .direct
                ),
            ],
            final: .custom("proxy")
        )
        let config = try session.build(.json(minimalJSON), options: .init(
            routing: routing,
            // Geo spellings under test, not files that must exist.
            geoCheck: false
        ))
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        XCTAssertEqual(value["routing"]?["domainStrategy"], .string("IPIfNonMatch"))
        XCTAssertEqual(value["routing"]?["rules"]?[0]?["domain"], .array([.string("geosite:ads"), .string("full:tracker.example.com")]))
        XCTAssertEqual(value["routing"]?["rules"]?[0]?["outboundTag"], .string("proxy"))
        XCTAssertEqual(value["routing"]?["rules"]?[1]?["ip"], .array([.string("geoip:private"), .string("192.168.0.0/16")]))
        XCTAssertEqual(value["routing"]?["rules"]?[1]?["port"], .string("80,443"))
        XCTAssertEqual(value["routing"]?["rules"]?[1]?["network"], .string("tcp"))
        XCTAssertEqual(value["routing"]?["rules"]?[1]?["protocol"], .array([.string("http"), .string("tls")]))
        XCTAssertEqual(value["routing"]?["rules"]?[1]?["inboundTag"], .array([.string("tunIn")]))
        XCTAssertEqual(value["routing"]?["rules"]?[1]?["outboundTag"], .string("direct"))
        // No `final` key: the destination arrives as a trailing
        // `network: "tcp,udp"` rule, which the engine accepts.
        XCTAssertNil(value["routing"]?["final"])
        let lastRule = value["routing"]?["rules"]?.arrayValue?.last
        XCTAssertEqual(lastRule?["type"], .string("field"))
        XCTAssertEqual(lastRule?["outboundTag"], .string("proxy"))
        XCTAssertEqual(lastRule?["network"], .string("tcp,udp"))
        XCTAssertEqual(Set((lastRule?.objectValue ?? [:]).keys), ["type", "network", "outboundTag"])
        // "direct" already exists in the skeleton, so nothing is duplicated.
        let tags = value["outbounds"]?.arrayValue?.compactMap { $0["tag"]?.stringValue } ?? []
        XCTAssertEqual(tags.filter { $0 == "direct" }.count, 1)
    }

    func testMissingStandardsAreAddedOnce() throws {
        let session = XraySession()
        let bare = #"{"inbounds":[],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        let routing = XrayRouting(
            rules: [
                .init(domains: ["example.com"], destination: .block),
                .init(inboundTags: ["dns-in"], destination: .dns),
            ],
            final: .direct
        )
        let config = try session.build(.json(bare), options: .init(routing: routing))
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        let outbounds = value["outbounds"]?.arrayValue ?? []
        let tags = outbounds.compactMap { $0["tag"]?.stringValue }
        XCTAssertEqual(tags.filter { $0 == "direct" }.count, 1)
        XCTAssertTrue(tags.contains("block"))
        XCTAssertTrue(tags.contains("dns-out"))
        XCTAssertEqual(value["outbounds"]?.arrayValue?.first(where: { $0["tag"] == .string("block") })?["protocol"], .string("blackhole"))
        XCTAssertEqual(value["outbounds"]?.arrayValue?.first(where: { $0["tag"] == .string("dns-out") })?["protocol"], .string("dns"))
    }

    func testNoRoutingLeavesDocumentAlone() throws {
        let session = XraySession()
        let config = try session.build(.json(minimalJSON))
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        XCTAssertNil(value["routing"])
    }


    // MARK: - Proxy destination resolution

    func testProxyDestinationResolvesToConvertedTag() throws {
        let session = XraySession()
        let config = try session.build(
            .shareLinks("vless://12345678-abcd-abcd-abcd-123456789abc@example.com:443?type=tcp&security=tls&encryption=none&sni=example.com#Node"),
            options: .init(routing: XrayRouting(final: .proxy))
        )
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        XCTAssertEqual(value["outbounds"]?[0]?["tag"], .string("Node"))
        XCTAssertNil(value["routing"]?["final"])
        XCTAssertEqual(value["routing"]?["rules"]?.arrayValue?.last?["outboundTag"], .string("Node"))
    }

    func testUntaggedProxyGetsProxyTag() throws {
        let session = XraySession()
        // Real proxy without a tag earns one; later stages agree on "proxy".
        let proxied = #"{"inbounds":[],"outbounds":[{"protocol":"vless","settings":{}}]}"#
        let config = try session.build(.json(proxied), options: .init(routing: XrayRouting(final: .proxy)))
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        XCTAssertEqual(value["outbounds"]?[0]?["tag"], .string("proxy"))
        XCTAssertNil(value["routing"]?["final"])
        XCTAssertEqual(value["routing"]?["rules"]?.arrayValue?.last?["outboundTag"], .string("proxy"))
    }

    func testFreedomNeverMasqueradesAsProxy() throws {
        let session = XraySession()
        // Labelling freedom "proxy" would bypass the tunnel; it throws and
        // names the fix.
        let bare = #"{"inbounds":[],"outbounds":[{"protocol":"freedom"}]}"#
        XCTAssertThrowsError(
            try session.build(.json(bare), options: .init(routing: XrayRouting(final: .proxy)))
        ) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains(".direct"), "got: \(message)")
        }
    }

    func testRoutingToProxyWithoutOutboundsThrows() throws {
        let session = XraySession()
        do {
            _ = try session.build(.json(#"{"inbounds":[]}"#), options: .init(routing: XrayRouting(final: .proxy)))
            XCTFail("expected an error")
        } catch let error as XrayError {
            guard case .invalidInput = error else {
                XCTFail("wrong error: \(error)")
                return
            }
        }
    }


    // MARK: - Rule validation

    func testEmptyRoutingRuleThrowsAtBuild() throws {
        let options = shared.options(
            routing: shared.routing(rules: [shared.routingRule()])
        )
        XCTAssertThrowsError(
            try shared.newSession().build(.json(minimalJSON), options: options)
        ) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("no destination"), "got: \(message)")
        }
    }

    func testDestinationOnlyRoutingRuleThrowsAtBuild() throws {
        let options = shared.options(
            routing: shared.routing(rules: [shared.routingRule(destination: .direct)])
        )
        XCTAssertThrowsError(
            try shared.newSession().build(.json(minimalJSON), options: options)
        ) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("selects nothing"), "got: \(message)")
        }
    }

    func testBuildRejectsEmptyRoutingFields() {
        for rule in [
            shared.routingRule(domains: ["example.com"], port: ""),
            shared.routingRule(domains: ["example.com"], network: " "),
            shared.routingRule(domains: ["example.com"], protocols: [""]),
        ] {
            let options = shared.options(routing: shared.routing(rules: [rule]))
            XCTAssertThrowsError(
                try shared.newSession().build(.json(minimalJSON), options: options)
            ) { error in
                guard case XrayError.invalidInput = error else {
                    return XCTFail("expected .invalidInput, got \(error)")
                }
            }
        }
    }

    func testCustomTagWarningDoesNotThrow() throws {
        var lines: [String] = []
        let session = Xray.shared.newSession { lines.append($0) }
        let options = shared.options(
            routing: shared.routing(rules: [
                shared.routingRule(domains: ["example.com"], destination: .custom("typo"))
            ])
        )
        // Unknown to the document, so it warns. The transform may still add
        // it, so it must not throw at build.
        XCTAssertNoThrow(try session.build(.json(minimalJSON), options: options))
        XCTAssertTrue(lines.contains { $0.contains("typo") }, "got: \(lines)")
    }

    func testDuplicateMatchAllAboveFinalWarns() throws {
        var lines: [String] = []
        let session = Xray.shared.newSession { lines.append($0) }
        let options = shared.options(
            routing: shared.routing(
                rules: [
                    shared.routingRule(network: "tcp,udp", destination: .direct),
                    shared.routingRule(network: "tcp,udp", destination: .direct),
                ],
                final: .direct
            )
        )
        XCTAssertNoThrow(try session.build(.json(minimalJSON), options: options))
        XCTAssertTrue(lines.contains { $0.contains("never fires") }, "got: \(lines)")
    }


    // MARK: - Proxy tag heuristic

    func testProxyTagSkipsDirectOutbound() throws {
        let doc = #"{"log":{"loglevel":"warning"},"inbounds":[],"outbounds":[{"protocol":"freedom"},{"protocol":"vless","tag":"v"}]}"#
        let options = shared.options(
            routing: shared.routing(rules: [shared.routingRule(domains: ["example.com"], destination: .proxy)])
        )
        let config = try shared.newSession().build(.json(doc), options: options)
        let object = try decoded(config.json)
        let rules = object["routing"]?["rules"]?.arrayValue ?? []
        XCTAssertEqual(rules.first?["outboundTag"], .string("v"))
        let outbounds = object["outbounds"]?.arrayValue ?? []
        XCTAssertNil(outbounds.first?["tag"]?.stringValue, "direct must not be tagged proxy")
    }

    func testProxyTagFallsBackToDirectOnly() throws {
        // Fail-closed: freedom-only has no proxy; aliasing `.proxy` to
        // `direct` would bypass the tunnel. The error names the fix.
        let doc = #"{"log":{"loglevel":"warning"},"inbounds":[],"outbounds":[{"protocol":"freedom"}]}"#
        let options = shared.options(
            routing: shared.routing(rules: [shared.routingRule(domains: ["example.com"], destination: .proxy)])
        )
        XCTAssertThrowsError(
            try shared.newSession().build(.json(doc), options: options)
        ) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains(".direct"), "got: \(message)")
        }
    }


    // MARK: - DNS-relay route

    func testTransformAddedRelayGetsRoute() throws {
        let doc = #"{"log":{"loglevel":"warning"},"dns":{},"inbounds":[],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        let options = shared.options(transform: { dict in
            var inbounds = dict["inbounds"]?.arrayValue ?? []
            inbounds.append(.object([
                "tag": .string("dns-in"),
                "protocol": .string("dokodemo-door"),
                "port": .int(5353),
            ]))
            dict["inbounds"] = .array(inbounds)
        })
        let config = try shared.newSession().build(.json(doc), options: options)
        let object = try decoded(config.json)
        let rules = object["routing"]?["rules"]?.arrayValue ?? []
        let relayed = rules.contains { rule in
            rule["inboundTag"] == .array([.string("dns-in")])
                && rule["outboundTag"] == .string("dns-out")
        }
        XCTAssertTrue(relayed, "transform-added dns-in must be routed to dns-out")
    }

    func testAssemblyWithoutDNSSectionStillRoutesRelay() throws {
        // Default assembly carries a relay but no dns section; route and
        // `dns-out` must still be backfilled.
        let config = try shared.proxyConfiguration(
            .outboundJson(#"{"protocol":"freedom","tag":"proxy"}"#)
        )
        let document = try decoded(config.json)
        guard case .object(let dict) = document,
              case .array(let outbounds) = dict["outbounds"] else {
            return XCTFail("assembled document has no outbounds")
        }
        XCTAssertTrue(
            outbounds.contains {
                $0.objectValue?["tag"]?.stringValue == "dns-out"
            },
            "dns-out was not backfilled"
        )
        guard case .object(let routing) = dict["routing"],
              case .array(let rules) = routing["rules"] else {
            return XCTFail("assembled document has no routing rules")
        }
        XCTAssertTrue(
            rules.contains {
                guard let rule = $0.objectValue else { return false }
                return rule["outboundTag"]?.stringValue == "dns-out"
                    && rule["inboundTag"]?.arrayValue?.compactMap({ $0.stringValue }).contains("dns-in") == true
            },
            "dns-in -> dns-out route missing"
        )
    }

    func testDNSRelayRouteAppended() throws {
        let json = #"{"inbounds":[{"tag":"dns-in","protocol":"dokodemo-door","listen":"127.0.0.1","port":1053,"settings":{"address":"1.1.1.1","port":53,"network":"udp"}}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        let config = try Xray.shared.newSession().build(
            .json(json),
            options: Xray.shared.options(
                routing: Xray.shared.routing(final: .direct),
                geoCheck: false,
                dns: Xray.shared.dns()
            )
        )
        let value = try decoded(config.json)
        let rules = value["routing"]?["rules"]?.arrayValue ?? []
        XCTAssertTrue(
            rules.contains(where: {
                $0["inboundTag"]?.arrayValue?.compactMap { $0.stringValue } == ["dns-in"]
                    && $0["outboundTag"]?.stringValue == "dns-out"
            }),
            "expected a dns-in → dns-out rule"
        )
        XCTAssertTrue(
            (value["outbounds"]?.arrayValue ?? []).contains(where: { $0["tag"]?.stringValue == "dns-out" })
        )
    }

    func testDNSRelayRouteNotDuplicated() throws {
        let json = #"{"inbounds":[{"tag":"dns-in","protocol":"dokodemo-door","listen":"127.0.0.1","port":1053,"settings":{"address":"1.1.1.1","port":53,"network":"udp"}}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        let already = Xray.shared.routingRule(inboundTags: ["dns-in"], destination: .dns)
        let config = try Xray.shared.newSession().build(
            .json(json),
            options: Xray.shared.options(
                routing: Xray.shared.routing(rules: [already], final: .direct),
                geoCheck: false,
                dns: Xray.shared.dns()
            )
        )
        let rules = try decoded(config.json)["routing"]?["rules"]?.arrayValue ?? []
        let relayRules = rules.filter {
            $0["inboundTag"]?.arrayValue?.compactMap { $0.stringValue } == ["dns-in"]
        }
        // User rule plus trailing match-all final; no injected twin.
        XCTAssertEqual(relayRules.count, 1)
    }

    func testDNSRelayRoutePrecedesFinalRule() throws {
        let json = #"{"inbounds":[{"tag":"dns-in","protocol":"dokodemo-door","listen":"127.0.0.1","port":1053,"settings":{"address":"1.1.1.1","port":53,"network":"udp"}}],"outbounds":[{"tag":"direct","protocol":"freedom"},{"tag":"p","protocol":"vless"}]}"#
        let config = try Xray.shared.newSession().build(
            .json(json),
            options: Xray.shared.options(routing: Xray.shared.routing(final: .proxy))
        )
        let rules = try decoded(config.json)["routing"]?["rules"]?.arrayValue ?? []
        let relayIndex = rules.firstIndex(where: {
            $0["inboundTag"]?.arrayValue?.compactMap { $0.stringValue } == ["dns-in"]
                && $0["outboundTag"]?.stringValue == "dns-out"
        })
        // The final catch-all is the trailing network-only rule.
        let finalIndex = rules.indices.last(where: {
            rules[$0]["network"]?.stringValue == "tcp,udp"
        })
        XCTAssertEqual(relayIndex, 0, "the relay route must come first so the final catch-all never claims relay traffic")
        XCTAssertNotNil(finalIndex)
        if let relayIndex, let finalIndex {
            XCTAssertLessThan(relayIndex, finalIndex)
        }
    }

}
