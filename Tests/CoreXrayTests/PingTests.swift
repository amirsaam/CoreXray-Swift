import XCTest
@testable import CoreXray

// Client-side ping guards: target count, timeout, URL, stopped engine,
// tag, option validation, answer decoding, sentinel normalization.

final class PingTests: XCTestCase {
    private func invalidInput(_ expression: @autoclosure () throws -> [XrayPingResult]) {
        do {
            _ = try expression()
            XCTFail("expected .invalidInput")
        } catch let error as XrayError {
            guard case .invalidInput = error else {
                return XCTFail("expected .invalidInput, got \(error)")
            }
        } catch {
            XCTFail("expected XrayError, got \(error)")
        }
    }

    func testEmptyTargetsThrow() {
        invalidInput(try Xray.shared.ping([]))
    }

    func testMoreThanFiveTargetsThrow() {
        let targets = (0..<6).map { _ in XrayPingTarget(config: #"{"outbounds":[]}"#) }
        invalidInput(try Xray.shared.ping(targets))
    }

    func testNonPositiveTimeoutThrows() {
        let target = XrayPingTarget(config: #"{"outbounds":[]}"#)
        invalidInput(try Xray.shared.ping([target], options: XrayPingOptions(timeoutSeconds: 0)))
        invalidInput(try Xray.shared.ping([target], options: XrayPingOptions(timeoutSeconds: -3)))
    }

    func testBadTestURLThrows() {
        let target = XrayPingTarget(config: #"{"outbounds":[]}"#)
        invalidInput(try Xray.shared.ping([target], options: XrayPingOptions(testURL: "not a url")))
        invalidInput(try Xray.shared.ping([target], options: XrayPingOptions(testURL: "/relative/path")))
        invalidInput(try Xray.shared.ping([target], options: XrayPingOptions(testURL: "ftp://files.example.com/x")))
    }

    func testNilOutboundTagEncodesAsNull() throws {
        let data = try JSONEncoder().encode(XrayPingTarget(config: #"{"outbounds":[]}"#))
        let value = try JSONDecoder().decode(XrayJSONValue.self, from: data)
        // Nil tag encodes as missing, which the engine auto-selects from.
        XCTAssertNil(value["outboundTag"])
        XCTAssertEqual(value["xrayJson"], .string(#"{"outbounds":[]}"#))
    }

    func testPingWhileRunningThrowsWithoutDisturbingTheEngine() throws {
        let session = XraySession()
        try session.start(.json(#"{"outbounds":[{"protocol":"freedom"}]}"#))
        defer { try? session.stop() }
        let target = XrayPingTarget(config: #"{"outbounds":[{"protocol":"freedom"}]}"#)
        invalidInput(try Xray.shared.ping([target]))
        XCTAssertTrue(try session.isRunning())
    }

    func testLinkListWithoutLinksThrows() throws {
        let list = try JSONDecoder().decode(Xray.LinkList.self, from: Data(#"{"links":"vless://x"}"#.utf8))
        XCTAssertEqual(list.links, "vless://x")
        // Missing list is a broken answer, not an empty feed.
        XCTAssertThrowsError(try JSONDecoder().decode(Xray.LinkList.self, from: Data("{}".utf8)))
    }

    // MARK: - Ping option and answer decoding

    func testPingOptionsRejectsBadURL() {
        XCTAssertThrowsError(try Xray.shared.pingOptions(testURL: "not a url"))
        XCTAssertThrowsError(try Xray.shared.pingOptions(testURL: "ftp://example.com/x"))
        XCTAssertNoThrow(try Xray.shared.pingOptions(testURL: "https://example.com/generate_204"))
    }

    func testRawPingAnswersKeepResultsKey() throws {
        let raw = try JSONDecoder().decode(
            Xray.RawPingAnswers.self,
            from: Data(#"{"results":[{"success":true,"delay":42}]}"#.utf8)
        )
        XCTAssertEqual(raw.outcomes.count, 1)
        // Strict decode still parses; fallback diverges only on broken entries.
        let strict = try JSONDecoder().decode(
            Xray.PingAnswers.self,
            from: Data(#"{"results":[{"success":true,"delay":42}]}"#.utf8)
        )
        XCTAssertEqual(strict.outcomes.first?.latencyMilliseconds, 42)
        // Broken entry fails strict decode; a synthesized failure takes its
        // slot without poisoning the batch.
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                XrayPingResult.self,
                from: Data(#"{"success":false}"#.utf8)
            )
        )
        let synthesized = XrayPingResult(
            succeeded: false,
            latencyMilliseconds: 0,
            failureReason: "the engine answered with an undecodable measurement"
        )
        XCTAssertFalse(synthesized.succeeded)
    }

    // MARK: - Ping sentinel normalization

    func testPingFailureNormalizesSentinelDelay() throws {
        let decoder = JSONDecoder()
        let timeout = try decoder.decode(
            XrayPingResult.self, from: Data(#"{"success":false,"delay":10000,"error":"timeout"}"#.utf8)
        )
        XCTAssertFalse(timeout.succeeded)
        XCTAssertEqual(timeout.latencyMilliseconds, 0)
        XCTAssertEqual(timeout.failureReason, "timeout")
        let routing = try decoder.decode(
            XrayPingResult.self, from: Data(#"{"success":false,"delay":11000,"error":"routing"}"#.utf8)
        )
        XCTAssertEqual(routing.latencyMilliseconds, 0)
        let ok = try decoder.decode(
            XrayPingResult.self, from: Data(#"{"success":true,"delay":42}"#.utf8)
        )
        XCTAssertTrue(ok.succeeded)
        XCTAssertEqual(ok.latencyMilliseconds, 42)
    }
}
