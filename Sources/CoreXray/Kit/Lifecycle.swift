import Foundation

// One-shot engine questions and lifecycle primitives on the shared instance.
// No validation is needed here. These are direct readings. The launch/stop
// pair `XraySession` funnels into.

extension Xray {
    /// Xray-core version compiled into the framework, e.g. "26.10.29".
    public func version() throws -> String {
        try LifecycleCalls.version()
    }

    /// Whether an engine instance started earlier in this process is running.
    public func isRunning() throws -> Bool {
        try LifecycleCalls.isRunning()
    }

    /// Starts this process's engine instance with the given Xray JSON
    /// configuration. Blocks until the engine is up. This is the raw
    /// primitive: launching over a running instance throws the engine's
    /// already-running refusal instead of replacing. Stop first, or start
    /// through `XraySession`, which replaces by stopping first.
    public func launch(_ configuration: String) throws {
        try LifecycleCalls.launch(configuration)
    }

    /// Stops this process's running engine instance.
    public func stop() throws {
        try LifecycleCalls.stop()
    }

    /// Sends a raw request document to the engine and returns the raw
    /// response document. Throws `XrayError` on engine-reported failure.
    /// Strings returned by the engine are malloc'd; the transport releases
    /// them internally, so no cleanup is left for callers.
    public func sendRawRequest(_ request: String) throws -> String {
        try LifecycleCalls.rawRequest(request)
    }
}

// Liveness probe: the engine answers and an instance is up.
extension Xray {
    /// True when an engine instance is up and answering on the bridge: the
    /// state call proves the instance exists, the version round-trip proves
    /// the bridge is alive. False (not a throw) when nothing is running.
    /// Poll this from a watchdog; a throw means the bridge itself is wedged.
    ///
    /// Each bridge call runs on its own thread with a short leash: a wedged
    /// bridge call never returns, so an unbounded wait would hang the
    /// caller the same way. Past the timeout this throws `.timedOut`
    /// instead of hanging. Treat that as wedged, not idle. The stuck
    /// thread is abandoned (it exits if the bridge ever answers); a wedged
    /// bridge plus a polling watchdog therefore accumulates one sleeper
    /// per poll, which is why wedged means restart the process.
    ///
    /// When the lane is legitimately busy (a launch or ping batch in
    /// flight), the probe waits for that call to finish instead of timing
    /// out against the queue and crying wedged: up to 15s of busy-wait on
    /// top of the probe timeouts below, so a health check during a launch
    /// answers late but truthfully. Sustained back-to-back saturation past
    /// that still reports wedged; poll when no launch or ping is in flight
    /// for instant answers.
    public func health() throws -> Bool {
        waitForLaneIdle()
        guard try awaitDetached(seconds: 5, LifecycleCalls.isRunning) else { return false }
        _ = try awaitDetached(seconds: 5, LifecycleCalls.version)
        return true
    }

    /// Waits for a busy lane to free (polling the occupancy record every
    /// 100ms, up to 15s) instead of queueing a probe behind live work and
    /// timing out on the queue. A call already older than the cap was
    /// stuck before this check arrived, so there is nothing to wait out:
    /// return at once and let the probe below confirm the wedge in ~5s.
    /// Reads atomics only, never the lane, so this adds no load to the
    /// work it waits for.
    private func waitForLaneIdle() {
        let cap: TimeInterval = 15
        let start = Date()
        while let busy = EngineTransport.currentOccupancy(),
              Date().timeIntervalSince(start) < cap {
            if Date().timeIntervalSince(busy.since) >= cap { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    /// Runs a blocking bridge call on a spare thread with a timeout, so a
    /// wedged CGo call cannot hang the caller forever. Throws `.timedOut`
    /// past the deadline; bridge failures pass through untouched.
    private func awaitDetached<T>(seconds: Int, _ work: @escaping () throws -> T) throws -> T {
        let lock = NSLock()
        var result: Result<T, Swift.Error>?
        let done = DispatchSemaphore(value: 0)
        Thread {
            let outcome: Result<T, Swift.Error>
            do { outcome = .success(try work()) } catch { outcome = .failure(error) }
            lock.withLock { result = outcome }
            done.signal()
        }.start()
        guard done.wait(timeout: .now() + .seconds(seconds)) == .success else {
            throw XrayError.timedOut("the bridge did not answer within \(seconds)s; it may be wedged")
        }
        switch lock.withLock({ result }) {
        case .success(let value):
            return value
        case .failure(let error):
            throw error
        case nil:
            throw XrayError.timedOut("the bridge answered with no result")
        }
    }
}
