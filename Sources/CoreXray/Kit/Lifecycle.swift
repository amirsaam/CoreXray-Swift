import Foundation

// Engine questions and launch primitives. These are direct readings;
// the launch/stop pair `XraySession` funnels into.

extension Xray {
    /// Xray-core version compiled into the framework, e.g. "26.10.29".
    public func version() throws -> String {
        try LifecycleCalls.version()
    }

    /// Whether an engine instance started earlier in this process is running.
    public func isRunning() throws -> Bool {
        try LifecycleCalls.isRunning()
    }

    /// Starts this process engine instance with the given Xray JSON.
    /// Blocks until up. Launching over a running instance throws the
    /// engine already-running refusal; stop first, or start through
    /// `XraySession`, which replaces by stopping first.
    public func launch(_ configuration: String) throws {
        try LifecycleCalls.launch(configuration)
    }

    /// Stops this process's running engine instance.
    public func stop() throws {
        try LifecycleCalls.stop()
    }

    /// Sends a raw request document and returns the raw response document.
    /// Throws `XrayError` on engine-reported failure. Returned strings are
    /// freed by the transport; no cleanup is left for callers.
    public func sendRawRequest(_ request: String) throws -> String {
        try LifecycleCalls.rawRequest(request)
    }
}

// Liveness probe: the engine answers and an instance is up.
extension Xray {
    /// True when an engine instance is up and answering on the bridge.
    /// False, not a throw, when nothing is running. A throw means the
    /// bridge itself is wedged. Poll from a watchdog; a wedged bridge
    /// needs a process restart because each poll abandons one sleeper
    /// thread. Waits up to 15s for a legitimately busy lane (launch or
    /// ping in flight) before probing, each probe timing out after 5s
    /// with `.timedOut`.
    public func health() throws -> Bool {
        waitForLaneIdle()
        guard try awaitDetached(seconds: 5, LifecycleCalls.isRunning) else { return false }
        _ = try awaitDetached(seconds: 5, LifecycleCalls.version)
        return true
    }

    /// Waits up to 15s for a busy lane to free, polling every 100ms. A call
    /// already older than the cap returns at once so the probe below can
    /// confirm the wedge.
    private func waitForLaneIdle() {
        let cap: TimeInterval = 15
        let start = Date()
        while let busy = EngineTransport.currentOccupancy(),
              Date().timeIntervalSince(start) < cap {
            if Date().timeIntervalSince(busy.since) >= cap { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    /// Runs a blocking bridge call on a spare thread with a timeout.
    /// Throws `.timedOut` past the deadline; bridge failures pass through.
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
