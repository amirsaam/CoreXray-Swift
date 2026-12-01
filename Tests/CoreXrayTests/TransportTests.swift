import XCTest
@testable import CoreXray

// Bridge wire contract: envelopes, hostile input, size bounds, error taxonomy.

final class TransportTests: XCTestCase {

    // MARK: - Status envelope

    func testStatusEnvelopeToleratesEveryBodyShape() throws {
        // Status calls accept missing, null, object, and scalar `data` across
        // versions. Only success/error decide.
        for body in ["", "\"data\":42,", "\"data\":null,", "\"data\":{\"x\":1},"] {
            let raw = "{\"success\":true,\(body)\"error\":\"\"}"
            let envelope = try EngineTransport.envelope(of: raw, as: XrayJSONValue?.self)
            XCTAssertNoThrow(try EngineTransport.resolvedStatus(envelope: envelope))
        }
        let failed = try EngineTransport.envelope(
            of: "{\"success\":false,\"error\":\"boom\"}", as: XrayJSONValue?.self)
        XCTAssertThrowsError(try EngineTransport.resolvedStatus(envelope: failed)) { error in
            guard case XrayError.engineFailed(let message) = error else {
                return XCTFail("expected .engineFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("boom"), "got: \(message)")
        }
    }

    func testNestingDepthGuardRejectsAttack() {
        // A thousand open brackets would exhaust the stack; the depth
        // pre-scan refuses first.
        let hostile = String(repeating: "[", count: 200)
        XCTAssertThrowsError(
            try EngineTransport.envelope(of: hostile, as: XrayJSONValue?.self)
        ) { error in
            guard case XrayError.bridgeFailed(let message) = error else {
                return XCTFail("expected .bridgeFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("nested"), "got: \(message)")
        }
    }


    // MARK: - Wire serialization

    func testSerializeSortsKeys() throws {
        let text = try EngineTransport.serialize(
            ["zebra": .int(1), "apple": .int(2), "mango": .object(["y": .bool(true), "b": .bool(false)])]
        )
        XCTAssertEqual(text, #"{"apple":2,"mango":{"b":false,"y":true},"zebra":1}"#)
    }


    // MARK: - Error taxonomy

    func testTimedOutCarriesHint() {
        let error = XrayError.timedOut("the bridge did not answer within 5.0s; it may be wedged")
        XCTAssertNotNil(error.errorDescription)
        XCTAssertFalse(error.recoveryHint?.isEmpty ?? true)
    }


    // MARK: - Bridge protocol

    func testBridgeProtocolVersionStillAccepted() throws {
        // Every bridge call sends apiVersion 3. If upstream requires a newer
        // envelope, this live round trip fails and forces a conscious update
        // of `EngineTransport.protocolVersion` before release.
        XCTAssertEqual(EngineTransport.protocolVersion, 3)
        XCTAssertFalse(try Xray.shared.version().isEmpty)
    }


    // MARK: - Request size bounds

    func testOversizedRequestFailsFastBeforeTheBridge() {
        // Requests above 16 MiB never cross the bridge.
        let oversized = String(repeating: "x", count: EngineTransport.maxRequestBytes + 1)
        do {
            _ = try Xray.shared.sendRawRequest(oversized)
            XCTFail("expected a rejection")
        } catch let error as XrayError {
            guard case .invalidInput(let message) = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
            XCTAssertTrue(message.contains("16 MiB"), "message should state the bound: \(message)")
        } catch {
            XCTFail("expected XrayError, got \(type(of: error))")
        }
    }

    func testSmallRequestStillReachesTheEngine() throws {
        // Small garbage reaches the engine and returns an engine failure.
        XCTAssertThrowsError(try Xray.shared.sendRawRequest("{\"apiVersion\":3,\"method\":\"no-such-method\"}")) { error in
            guard case XrayError.engineFailed = error else {
                return XCTFail("expected .engineFailed, got \(error)")
            }
        }
    }

}
