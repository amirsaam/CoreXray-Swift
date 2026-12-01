import XCTest
@testable import CoreXray

// Lifecycle: deadline cleanup, epochs, log adoption, pure build, stale
// fd clearing, superseded launches, restarts, deadline paths.
final class LifecycleFixTests: XCTestCase {
    private var tempDir: URL!
    private let minimalJSON = #"{"log":{"loglevel":"warning"},"inbounds":[],"outbounds":[{"tag":"direct","protocol":"freedom"}]}"#

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreXrayLifecycleFixTests")
            .appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? Xray.shared.stop()
        unsetenv("xray.tun.fd")
        unsetenv("XRAY_TUN_FD")
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func wait(
        upTo seconds: Double = 3,
        for condition: () -> Bool,
        _ message: String
    ) async throws {
        let rounds = Int(seconds * 20)
        for _ in 0 ..< rounds {
            if condition() { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail(message)
    }

    // MARK: - Timeout stops its orphan

    func testTimeoutCompensationStopsOrphan() async throws {
        let session = Xray.shared.newSession()
        // Semaphore gate: launch cannot win early on a slow runner.
        let release = DispatchSemaphore(value: 0)
        session.launchOverride = { _ in _ = release.wait(timeout: .now() + 30) }
        defer { session.launchOverride = nil }
        do {
            try await session.start(.json(minimalJSON), deadline: 0.05)
            XCTFail("expected .timedOut")
        } catch let error as XrayError {
            guard case .timedOut = error else {
                return XCTFail("wrong error: \(error)")
            }
        }
        // Release the orphan; parked compensation settles it, then stops the
        // idle engine.
        release.signal()
        try await wait(for: {
            session.recentLogs().contains(where: { $0.contains("engine stopped") })
        }, "timed-out start left its orphan running")
        XCTAssertNil(session.connectedSince)
        XCTAssertFalse(try session.isRunning())
    }

    // MARK: - Every start bumps the epoch

    func testStaleTimeoutCannotKillFreshStart() async throws {
        let session = Xray.shared.newSession()
        // Same gate: timer only has to fire within the backstop.
        let release = DispatchSemaphore(value: 0)
        session.launchOverride = { _ in _ = release.wait(timeout: .now() + 30) }
        do {
            try await session.start(.json(minimalJSON), deadline: 0.05)
            XCTFail("expected .timedOut")
        } catch let error as XrayError {
            guard case .timedOut = error else {
                return XCTFail("wrong error: \(error)")
            }
        }
        session.launchOverride = nil
        // Fresh sync start bumps the epoch, so stale compensation stands down.
        try session.start(rawJSON: minimalJSON)
        // Release after the fresh start; the orphan is unsettled while the
        // new instance comes up.
        release.signal()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertTrue(try session.isRunning())
        XCTAssertNotNil(session.connectedSince)
        XCTAssertFalse(
            session.recentLogs().contains(where: { $0.contains("stopping engine") }),
            "stale timeout killed a newer launch"
        )
        try session.stop()
    }

    // MARK: - Log paths adopted at launch

    func testAsyncStartAdoptsLogPaths() async throws {
        let logFile = tempDir.appendingPathComponent("async-error.log")
        try "seeded line\n".write(to: logFile, atomically: true, encoding: .utf8)
        let options = Xray.shared.options(log: Xray.shared.log(error: logFile.path))
        let session = Xray.shared.newSession()
        session.launchOverride = { _ in }
        defer { session.launchOverride = nil }
        try await session.start(.json(minimalJSON), options: options)
        let tail = try session.recentEngineLogs(.error, lines: 5)
        XCTAssertTrue(tail.contains(where: { $0.contains("seeded line") }))
    }

    func testDeadlineStartAdoptsLogPaths() async throws {
        let logFile = tempDir.appendingPathComponent("deadline-error.log")
        try "seeded line\n".write(to: logFile, atomically: true, encoding: .utf8)
        let options = Xray.shared.options(log: Xray.shared.log(error: logFile.path))
        let session = Xray.shared.newSession()
        session.launchOverride = { _ in }
        defer { session.launchOverride = nil }
        try await session.start(.json(minimalJSON), options: options, deadline: 10)
        let tail = try session.recentEngineLogs(.error, lines: 5)
        XCTAssertTrue(tail.contains(where: { $0.contains("seeded line") }))
    }

    func testFailedLaunchKeepsPreviousTail() async throws {
        // Good run first, adopting its file; a failing launch must not
        // clobber recorded paths.
        let goodFile = tempDir.appendingPathComponent("good-error.log")
        try "good run\n".write(to: goodFile, atomically: true, encoding: .utf8)
        let session = Xray.shared.newSession()
        let options = Xray.shared.options(log: Xray.shared.log(error: goodFile.path))
        let goodJSON = try Xray.shared.configuration(.json(minimalJSON), options: options).json
        try session.start(rawJSON: goodJSON)
        let adopted = try session.recentEngineLogs(.error, lines: 5)
        XCTAssertTrue(adopted.contains(where: { $0.contains("good run") }))
        // Rebuild with another log file but fail through the deadline path;
        // the recorded path must still be the good run.
        let badFile = tempDir.appendingPathComponent("bad-error.log")
        try "bad run\n".write(to: badFile, atomically: true, encoding: .utf8)
        let badOptions = Xray.shared.options(log: Xray.shared.log(error: badFile.path))
        let badJSON = try Xray.shared.configuration(.json(minimalJSON), options: badOptions).json
        session.launchOverride = { _ in throw XrayError.bridgeFailed("no engine here") }
        defer { session.launchOverride = nil }
        do {
            try await session.start(.json(badJSON), deadline: 10)
            XCTFail("expected .bridgeFailed")
        } catch let error as XrayError {
            guard case .bridgeFailed = error else {
                return XCTFail("wrong error: \(error)")
            }
        }
        let tail = try session.recentEngineLogs(.error, lines: 5)
        XCTAssertTrue(tail.contains(where: { $0.contains("good run") }))
        XCTAssertFalse(tail.contains(where: { $0.contains("bad run") }))
        try session.stop()
    }

    // MARK: - Build purity and stale descriptor clearing

    func testBuildLeavesProcessEnvironmentAlone() throws {
        setenv("xray.tun.fd", "999", 1)
        setenv("XRAY_TUN_FD", "888", 1)
        let tun = try Xray.shared.tun()
        let config = try Xray.shared.configuration(
            .json(minimalJSON), options: Xray.shared.options(tun: tun)
        )
        XCTAssertEqual(String(cString: getenv("xray.tun.fd")), "999")
        XCTAssertEqual(String(cString: getenv("XRAY_TUN_FD")), "888")
        let object = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        // Build stays pure, but the document carries an empty fd so launch
        // overwrites a stale cached descriptor too.
        XCTAssertEqual(object["env"], .object(["xray.tun.fd": .string("")]))
    }

    func testLaunchClearsStaleDescriptor() async throws {
        setenv("xray.tun.fd", "999", 1)
        setenv("XRAY_TUN_FD", "888", 1)
        let tun = try Xray.shared.tun()
        let session = Xray.shared.newSession()
        session.launchOverride = { _ in }
        defer { session.launchOverride = nil }
        try await session.start(
            .json(minimalJSON),
            options: Xray.shared.options(tun: tun),
            deadline: 10
        )
        XCTAssertNil(getenv("xray.tun.fd"), "stale fd must be cleared at launch")
        XCTAssertNil(getenv("XRAY_TUN_FD"), "stale fd must be cleared at launch")
    }

    func testLaunchKeepsDocumentDescriptor() async throws {
        // Document descriptor wins; stale process fd stays untouched.
        setenv("xray.tun.fd", "999", 1)
        let tun = try Xray.shared.tun(fileDescriptor: 7)
        let session = Xray.shared.newSession()
        session.launchOverride = { _ in }
        defer { session.launchOverride = nil }
        let config = try Xray.shared.configuration(
            .json(minimalJSON), options: Xray.shared.options(tun: tun)
        )
        try await session.start(.json(config.json), deadline: 10)
        let object = try JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8))
        XCTAssertEqual(object["env"]?["xray.tun.fd"], .string("7"))
        XCTAssertEqual(
            String(cString: getenv("xray.tun.fd")),
            "999",
            "a descriptor the process already holds is not the session's to clear"
        )
    }

    // MARK: - Superseded launches stamp nothing

    func testLateSuccessAfterStopDoesNotStamp() async throws {
        let session = Xray.shared.newSession()
        // Semaphore gate: stop always lands before the launch settles.
        let release = DispatchSemaphore(value: 0)
        session.launchOverride = { _ in _ = release.wait(timeout: .now() + 30) }
        defer { session.launchOverride = nil }
        let task = Task { try await session.start(.json(minimalJSON), deadline: 10) }
        try await Task.sleep(nanoseconds: 50_000_000)
        try session.stop()
        release.signal()
        try await task.value
        XCTAssertNil(session.connectedSince, "superseded launch must not stamp")
        XCTAssertFalse(try session.isRunning())
    }

    // MARK: - Deadline bounds the wait itself

    func testDeadlineBoundsTheWait() async throws {
        let session = Xray.shared.newSession()
        // Semaphore gate: timer only has to fire within the backstop.
        let release = DispatchSemaphore(value: 0)
        session.launchOverride = { _ in _ = release.wait(timeout: .now() + 30) }
        defer { session.launchOverride = nil }
        let started = Date()
        do {
            try await session.start(.json(minimalJSON), deadline: 0.1)
            XCTFail("expected .timedOut")
        } catch let error as XrayError {
            guard case .timedOut = error else {
                return XCTFail("wrong error: \(error)")
            }
        }
        release.signal()
        XCTAssertLessThan(
            Date().timeIntervalSince(started), 2.0,
            "the deadline must bound the call, not join the orphan"
        )
        XCTAssertNil(session.connectedSince)
    }

    // MARK: - ensureAssets rejects garbage before downloading

    func testEnsureAssetsRejectsUnparseableConfig() async throws {
        let config = XrayConfig(json: "[[[not json")
        do {
            _ = try await Xray.shared.ensureAssets(for: config, in: tempDir)
            XCTFail("expected .invalidInput")
        } catch let error as XrayError {
            guard case .invalidInput(let message) = error else {
                return XCTFail("wrong error: \(error)")
            }
            XCTAssertTrue(message.contains("could not parse"))
        }
        let contents = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertTrue(contents.isEmpty, "nothing may be fetched for garbage input")
    }

    // MARK: - Pre-cancelled deadline start throws cancellation

    func testPreCancelledDeadlineStartThrowsCancellation() async throws {
        for _ in 1...10 {
            let session = Xray.shared.newSession()
            let release = DispatchSemaphore(value: 0)
            session.launchOverride = { _ in _ = release.wait(timeout: .now() + 30) }
            let task = Task { try await session.start(.json(minimalJSON), deadline: 10) }
            task.cancel()
            do {
                _ = try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await task.value }
                    group.addTask {
                        try await Task.sleep(nanoseconds: 3_000_000_000)
                        throw XrayError.timedOut("pre-cancelled start did not return")
                    }
                    try await group.next()
                    group.cancelAll()
                }
                release.signal()
                XCTFail("expected CancellationError")
            } catch is CancellationError {
                release.signal()
            } catch {
                release.signal()
                XCTFail("expected CancellationError, got \(error)")
            }
        }
    }

    // MARK: - Lane record means executing, never queued

    func testQueuedCallsSetNoRecord() async throws {
        let holder = Task.detached { EngineTransport.testHoldLane(method: "holder", seconds: 5) }
        try await Task.sleep(nanoseconds: 500_000_000)
        let queued = Task.detached { EngineTransport.testHoldLane(method: "queued", seconds: 0.1) }
        try await Task.sleep(nanoseconds: 500_000_000)
        let record = EngineTransport.currentOccupancy()
        XCTAssertEqual(record?.method, "holder", "a queued call must not overwrite the executing call's record")
        await holder.value
        await queued.value
    }

    // MARK: - Health waits for a busy lane

    func testHealthWaitsForBusyLane() async throws {
        // Held past the probe timeout: without busy-wait the probe would
        // queue and report a wedge that never existed.
        let holder = Task.detached { EngineTransport.testHoldLane(seconds: 7) }
        try await Task.sleep(nanoseconds: 500_000_000)
        let start = Date()
        let running = try Xray.shared.health()
        XCTAssertFalse(running, "no engine runs in this test")
        XCTAssertGreaterThanOrEqual(
            Date().timeIntervalSince(start), 6.0,
            "health must wait for the lane, not time out against the queue"
        )
        await holder.value
    }

    // MARK: - Released session orphan is reaped

    func testReleasedSessionTimeoutReapsOrphanAndDeallocates() async throws {
        let release = DispatchSemaphore(value: 0)
        weak var weakSession: XraySession?
        do {
            let session = Xray.shared.newSession()
            weakSession = session
            session.launchOverride = { _ in _ = release.wait(timeout: .now() + 30) }
            defer { session.launchOverride = nil }
            do {
                try await session.start(.json(minimalJSON), deadline: 0.05)
                XCTFail("expected .timedOut")
            } catch let error as XrayError {
                guard case .timedOut = error else {
                    return XCTFail("wrong error: \(error)")
                }
            }
        }
        release.signal()
        try await wait(for: { weakSession == nil }, "session leaked past its orphan")
        try await wait(for: { (try? Xray.shared.isRunning()) == false }, "orphan kept running")
    }

    // MARK: - Cross-session epochs

    func testStaleTimeoutCleanupStandsDownForNewerStart() async throws {
        // First launch hangs past deadline, so cleanup parks. A second start
        // before the orphan settles must survive its arrival.
        let first = Xray.shared.newSession()
        // Semaphore gate: launch cannot win early on a slow runner.
        let release = DispatchSemaphore(value: 0)
        first.launchOverride = { _ in _ = release.wait(timeout: .now() + 30) }
        defer {
            first.launchOverride = nil
            try? Xray.shared.stop()
        }
        do {
            try await first.start(.json(minimalJSON), deadline: 0.05)
            XCTFail("expected a timeout")
        } catch let error as XrayError {
            guard case .timedOut = error else {
                return XCTFail("expected .timedOut, got \(error)")
            }
        }
        XCTAssertNil(first.connectedSince)
        let second = Xray.shared.newSession()
        try second.start(rawJSON: minimalJSON)
        // Orphan still unsettled: releasing now proves parked cleanup stands
        // down against the newer instance.
        release.signal()
        XCTAssertTrue(try Xray.shared.isRunning())
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertTrue(
            try Xray.shared.isRunning(),
            "the stale timeout cleanup killed the newer instance"
        )
        XCTAssertNotNil(second.connectedSince)
    }

    func testDeadlineStartCancellationIsPrompt() async throws {
        let session = Xray.shared.newSession()
        session.launchOverride = { _ in Thread.sleep(forTimeInterval: 5) }
        defer { session.launchOverride = nil }
        let task = Task {
            try await session.start(.json(minimalJSON), deadline: 30)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        let waited = Date()
        do {
            try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(waited), 5)
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertNil(session.connectedSince)
        XCTAssertFalse(try Xray.shared.isRunning())
    }

    // MARK: - Restart and deadline paths

    func testSecondStartReplacesFirst() throws {
        let session = Xray.shared.newSession()
        try session.start(rawJSON: minimalJSON)
        XCTAssertTrue(try session.isRunning())
        XCTAssertNotNil(session.connectedSince)
        // Second launch on the same session replaces the first.
        try session.start(rawJSON: minimalJSON)
        XCTAssertTrue(try session.isRunning())
        XCTAssertNotNil(session.connectedSince)
        try session.stop()
        XCTAssertFalse(try session.isRunning())
    }

    func testDeadlineExceededThrowsTimedOut() async throws {
        let session = Xray.shared.newSession()
        // Semaphore gate: launch cannot win early on a slow runner.
        let release = DispatchSemaphore(value: 0)
        session.launchOverride = { _ in _ = release.wait(timeout: .now() + 30) }
        defer { session.launchOverride = nil }
        do {
            try await session.start(.json(minimalJSON), deadline: 0.05)
            XCTFail("expected .timedOut")
        } catch let error as XrayError {
            guard case .timedOut = error else {
                return XCTFail("wrong error: \(error)")
            }
        }
        release.signal()
        XCTAssertNil(session.connectedSince)
        XCTAssertFalse(try session.isRunning())
    }
}
