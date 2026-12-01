import XCTest
@testable import CoreXray

// Configuration validation: offline structure, external files, build purity.

final class ConfigTests: XCTestCase {
    private let shared = Xray.shared
    private let minimalJSON = """
    {"log":{"loglevel":"warning"},"inbounds":[{"tag":"socks-in","protocol":"socks","listen":"127.0.0.1","port":1080}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
    """

    private func decoded(_ json: String) throws -> XrayJSONValue {
        try JSONDecoder().decode(XrayJSONValue.self, from: Data(json.utf8))
    }

    // MARK: - Offline structure

    func testValidateOfflineRejectsNonArraySections() {
        let json = #"{"inbounds":{},"outbounds":[]}"#
        let config = XrayConfig(json: json)
        XCTAssertThrowsError(try config.validateOffline()) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("inbounds"), "got: \(message)")
        }
    }

    func testOfflineSectionListMatchesEngine() throws {
        // Every known section must survive the engine check; shapes mirror
        // factory output. Unknown keys are ignored on both sides; `reverse`
        // is rejected by both.
        let doc = """
        {"log":{"loglevel":"warning"},\
        "metrics":{"tag":"m","listen":"127.0.0.1:18081"},"stats":{},\
        "observatory":{"subjectSelector":["proxy"],"probeURL":"https://www.google.com/generate_204","probeInterval":"1m"},\
        "burstObservatory":{"pingConfig":{"destination":"https://www.google.com/generate_204","interval":"1m","timeout":"30s"},"subjectSelector":["proxy"]},\
        "dns":{},"fakedns":[{"ipPool":"198.18.0.0/16","poolSize":512}],"fakeDns":[{"ipPool":"198.18.0.0/16","poolSize":512}],\
        "inbounds":[],"outbounds":[{"tag":"proxy","protocol":"freedom"}],\
        "routing":{"rules":[]},"policy":{"system":{"statsInboundUplink":true}},\
        "transport":{},"api":{"tag":"api"},"script":{},"env":{},"remarks":"parity",\
        "version":{},"geodata":{}}
        """
        try XrayConfig(json: doc).validate()
    }

    func testOfflineRejectsReverseSection() throws {
        // Unknown-key tolerance excepts `reverse`: the engine rejects the
        // removed legacy portal instead of ignoring it.
        XCTAssertThrowsError(try XrayConfig(json: #"{"reverse":{}}"#).validateOffline()) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("reverse"), "got: \(message)")
        }
    }


    // MARK: - External file references

    func testExtReferenceCollection() throws {
        let json = #"{"routing":{"rules":[{"domain":["ext:custom.dat:tag"]}]},"dns":{}}"#
        guard let object = try decoded(json).objectValue else {
            return XCTFail("test document did not decode to an object")
        }
        XCTAssertEqual(XrayGeoAssets.referencedExternalFiles(in: object), ["custom.dat"])
        XCTAssertTrue(XrayGeoAssets.referenced(in: object).isEmpty)
    }

    func testExtReferenceMissingFileThrows() throws {
        guard let object = try decoded(#"{"routing":{"rules":[{"ip":["ext:custom.dat:private"]}]}}"#).objectValue else {
            return XCTFail("test document did not decode to an object")
        }
        XCTAssertThrowsError(
            try XrayGeoAssets.check(externalFiles: XrayGeoAssets.referencedExternalFiles(in: object), env: nil)
        ) { error in
            guard case XrayError.geoAssets(let message) = error else {
                return XCTFail("expected .geoAssets, got \(error)")
            }
            XCTAssertTrue(message.contains("custom.dat"), "got: \(message)")
        }
    }

    func testExternalFilesRejectEmptyFilename() {
        XCTAssertThrowsError(
            try XrayGeoAssets.check(externalFiles: [""], env: nil)
        ) { error in
            guard case XrayError.geoAssets(let message) = error else {
                return XCTFail("expected .geoAssets, got \(error)")
            }
            XCTAssertTrue(message.contains("no filename"), "got: \(message)")
        }
    }


    // MARK: - Build purity

    func testBuildIsIdempotentOverAllOptionKinds() throws {
        let tun = try shared.tun(fileDescriptor: 7)
        let options = shared.options(
            sniffing: shared.sniffing(),
            routing: shared.routing(final: .direct),
            credentials: shared.credentials(username: "u", password: "p"),
            tun: tun,
            environment: ["xray.location.asset": "/tmp"],
            geoCheck: false,
            dns: shared.dns(hosts: ["example.com": "1.2.3.4"]),
            log: shared.log(level: .warning),
            metricsPort: 18081
        )
        let session = shared.newSession()
        let first = try session.build(.json(minimalJSON), options: options)
        let second = try session.build(.json(first.json), options: options)
        XCTAssertEqual(first.json, second.json, "re-applying the same options must not change the document")
        let object = try decoded(second.json)
        let tuns = object["inbounds"]?.arrayValue?.filter { $0["protocol"] == .string("tun") } ?? []
        XCTAssertEqual(tuns.count, 1, "exactly one TUN inbound after two builds")
    }

    func testContentsOfMissingFileIsInvalidInput() {
        let session = shared.newSession()
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-config-\(UUID().uuidString).json")
        XCTAssertThrowsError(try session.start(contentsOf: missing)) { error in
            guard case XrayError.invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains(missing.path), "got: \(message)")
        }
    }

    func testValidateDoesNotApplyDocumentEnv() throws {
        let marker = "/tmp/validate-probe-\(UUID().uuidString)"
        let old = getenv("xray.location.asset").map { String(cString: $0) }
        unsetenv("xray.location.asset")
        defer {
            if let old { setenv("xray.location.asset", old, 1) }
            else { unsetenv("xray.location.asset") }
        }
        let doc = #"{"log":{"loglevel":"warning"},"env":{"xray.location.asset":"\#(marker)"},"inbounds":[],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#
        try XrayConfig(json: doc).validate()
        XCTAssertNil(
            getenv("xray.location.asset"),
            "validate must not apply the document env to the process"
        )
    }

}
