import Foundation

// Port discovery. `findAvailablePorts` is the snapshot for a free number;
// `verifyAvailablePorts` adds the local bind check for engine listeners.

extension Xray {
    /// Asks the engine for TCP ports nothing else on this machine is
    /// listening on. Reserves nothing; the answer is a snapshot that can be
    /// taken before launch. Use for local inbound `port` fields.
    public func findAvailablePorts(count: Int = 1, excluding: [Int] = []) throws -> [Int] {
        guard count > 0 else {
            throw XrayError.invalidInput("findAvailablePorts needs a count of at least 1")
        }
        guard count <= 1024 else {
            throw XrayError.invalidInput("findAvailablePorts needs a count of at most 1024; request fewer at a time")
        }
        guard excluding.allSatisfy({ (1 ... 65_535).contains($0) }) else {
            throw XrayError.invalidInput("findAvailablePorts excluding holds ports outside 1...65535")
        }
        return try PortCalls.spare(count: count, excluding: excluding)
    }

    /// Same as `findAvailablePorts`, but every returned port also passes a
    /// TCP bind against 127.0.0.1. Ports that fail the bind are skipped;
    /// throws `.bridgeFailed` when not enough bindable ports turn up.
    /// Prefer it for any port the engine will listen on.
    public func verifyAvailablePorts(count: Int = 1, excluding: [Int] = []) throws -> [Int] {
        guard count > 0 else {
            throw XrayError.invalidInput("verifyAvailablePorts needs a count of at least 1")
        }
        guard count <= 1024 else {
            throw XrayError.invalidInput("verifyAvailablePorts needs a count of at most 1024; request fewer at a time")
        }
        guard excluding.allSatisfy({ (1 ... 65_535).contains($0) }) else {
            throw XrayError.invalidInput("verifyAvailablePorts excluding holds ports outside 1...65535")
        }
        return try PortCalls.verify(count: count, excluding: excluding)
    }
}
