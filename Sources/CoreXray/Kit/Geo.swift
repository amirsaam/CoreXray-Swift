import Foundation

// GeoIP/GeoSite database files: inventory and fetching.

/// Which database a file holds.
public enum XrayGeoDatabase: String, Sendable {
    case geosite
    case geoip

    /// How the engine spells it on the wire and in output filenames.
    var engineName: String {
        switch self {
        case .geosite: return "domain"
        case .geoip: return "ip"
        }
    }
}

/// Configure URLs before the first download, then treat the instance as
/// read-only: concurrent downloads are safe, concurrent reconfiguration
/// is not. URLs may be `https` or `file`. Redirects are followed;
/// authentication is not. Downloads trust the transport TLS, and the gate
/// checks shape, not signature.
public final class XrayGeoDownloader: @unchecked Sendable {
    /// Default source for the IP database.
    public static let defaultGeoIPURL: URL = {
        guard let url = URL(string: "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat") else {
            preconditionFailure("bundled default GeoIP URL is malformed")
        }
        return url
    }()

    /// Default source for the site database.
    public static let defaultGeoSiteURL: URL = {
        guard let url = URL(string: "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat") else {
            preconditionFailure("bundled default GeoSite URL is malformed")
        }
        return url
    }()

    /// Default source for the IP database. Lock-guarded; treat both URLs
    /// as set-once configuration.
    public var geoIPURL: URL {
        get { stateLock.withLock { _geoIPURL } }
        set { stateLock.withLock { _geoIPURL = newValue } }
    }
    private var _geoIPURL: URL

    /// Default source for the site database.
    public var geoSiteURL: URL {
        get { stateLock.withLock { _geoSiteURL } }
        set { stateLock.withLock { _geoSiteURL = newValue } }
    }
    private var _geoSiteURL: URL

    /// Transport for downloads. Set once before the first download.
    internal var urlSession: URLSession {
        get { stateLock.withLock { _urlSession } }
        set { stateLock.withLock { _urlSession = newValue } }
    }
    private var _urlSession: URLSession = .shared
    private let stateLock = NSLock()
    /// Serializes the stage-then-replace window across concurrent fetches
    /// of the same file.
    private static let replaceLock = NSLock()

    internal init(
        geoIPURL: URL? = nil,
        geoSiteURL: URL? = nil
    ) {
        self._geoIPURL = geoIPURL ?? Self.defaultGeoIPURL
        self._geoSiteURL = geoSiteURL ?? Self.defaultGeoSiteURL
    }

    /// Downloads both databases into `directory`, creating it as needed and
    /// replacing same-named files atomically. Progress runs 0.0 to 1.0
    /// across both files.
    public func download(
        into directory: URL,
        geoIPURL: URL? = nil,
        geoSiteURL: URL? = nil,
        onProgress: ((Double) -> Void)? = nil
    ) async throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw XrayError.bridgeFailed("could not create the geo directory \(directory.path): \(error.localizedDescription)")
        }
        let ipSource = geoIPURL ?? self.geoIPURL
        let siteSource = geoSiteURL ?? self.geoSiteURL
        let tracker = ProgressTracker(report: onProgress)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await self.fetch(from: ipSource, to: directory.appendingPathComponent("geoip.dat")) { fraction in
                    tracker.setIP(fraction)
                }
            }
            group.addTask {
                try await self.fetch(from: siteSource, to: directory.appendingPathComponent("geosite.dat")) { fraction in
                    tracker.setSite(fraction)
                }
            }
            try await group.waitForAll()
        }
    }

    /// Downloads only the databases in `databases` that are missing or
    /// unreadable in `directory`, creating it as needed.
    func fetchMissing(
        _ databases: [XrayGeoDatabase],
        into directory: URL,
        geoIPURL: URL? = nil,
        geoSiteURL: URL? = nil,
        onProgress: ((Double) -> Void)? = nil
    ) async throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw XrayError.bridgeFailed("could not create the geo directory \(directory.path): \(error.localizedDescription)")
        }
        var wanted: Set<XrayGeoDatabase> = []
        for database in databases {
            let path = directory.appendingPathComponent("\(database.rawValue).dat").path
            if !XrayGeoAssets.verify(at: path) {
                wanted.insert(database)
            }
        }
        guard !wanted.isEmpty else { return }
        let ipSource = geoIPURL ?? self.geoIPURL
        let siteSource = geoSiteURL ?? self.geoSiteURL
        let tracker = ProgressTracker(report: onProgress)
        try await withThrowingTaskGroup(of: Void.self) { group in
            if wanted.contains(.geoip) {
                group.addTask {
                    try await self.fetch(from: ipSource, to: directory.appendingPathComponent("geoip.dat")) { fraction in
                        tracker.setIP(fraction)
                    }
                }
            }
            if wanted.contains(.geosite) {
                group.addTask {
                    try await self.fetch(from: siteSource, to: directory.appendingPathComponent("geosite.dat")) { fraction in
                        tracker.setSite(fraction)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    // MARK: - Private

    private func fetch(
        from url: URL,
        to destination: URL,
        progress: @Sendable @escaping (Double) -> Void
    ) async throws {
        // Atomic: the previous file stays until the new bytes land in a
        // staging sibling and pass the gate. Staging names are unique per
        // call; concurrent fetches serialize across the tail. Last writer
        // wins. Stale siblings are swept under the same lock.
        let staging = destination.appendingPathExtension("part-\(UUID().uuidString.prefix(8))")
        let current = DownloadTaskBox()
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    var observation: NSKeyValueObservation?
                    let task = urlSession.downloadTask(with: URLRequest(url: url)) { tempURL, response, error in
                        observation?.invalidate()
                        // Host plus path only: sources are often signed links.
                        let shown = (url.host ?? "") + url.path
                        if let error {
                            continuation.resume(throwing: Self.downloadError(error, url: url))
                            return
                        }
                        // Non-HTTP responses are accepted as-is; only HTTP
                        // responses are status-checked.
                        if let http = response as? HTTPURLResponse {
                            guard http.statusCode == 200 else {
                                continuation.resume(throwing: XrayError.bridgeFailed(
                                    "download of \(shown) failed with HTTP \(http.statusCode)"))
                                return
                            }
                        }
                        guard let tempURL else {
                            continuation.resume(throwing: XrayError.bridgeFailed(
                                "download of \(shown) finished without a file"))
                            return
                        }
                        do {
                            // The whole tail runs under one lock. The sweep runs
                            // before this staging sibling exists, so it only
                            // removes stale orphans.
                            try Self.replaceLock.withLock {
                                Self.sweepStagingSiblings(of: destination)
                                try FileManager.default.moveItem(at: tempURL, to: staging)
                                // A bad body never displaces a good file. The
                                // staging sibling is removed before throwing.
                                guard XrayGeoAssets.verify(at: staging.path) else {
                                    try? FileManager.default.removeItem(at: staging)
                                    throw XrayError.bridgeFailed(
                                        "download of \(shown) failed verification")
                                }
                                do {
                                    // Atomic when the destination exists: readers
                                    // see the old file or the new one.
                                    _ = try FileManager.default.replaceItemAt(
                                        destination, withItemAt: staging,
                                        backupItemName: nil, options: [])
                                } catch {
                                    // First install: fall back to a plain move.
                                    guard !FileManager.default.fileExists(atPath: destination.path) else { throw error }
                                    try? FileManager.default.removeItem(at: destination)
                                    try FileManager.default.moveItem(at: staging, to: destination)
                                }
                            }
                            continuation.resume()
                        } catch {
                            continuation.resume(throwing: Self.downloadError(error, url: url))
                        }
                    }
                    observation = task.progress.observe(\.fractionCompleted) { value, _ in
                        Task { @MainActor in progress(value.fractionCompleted) }
                    }
                    current.task = task
                    // Already cancelled while setting up: stop before leaving
                    // a download running.
                    if Task.isCancelled { task.cancel() }
                    task.resume()
                }
            } onCancel: {
                current.task?.cancel()
            }
        } catch {
            // Staging sibling never survives a failure.
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    /// Removes staging siblings left by a killed download. Best effort.
    private static func sweepStagingSiblings(of destination: URL) {
        let directory = destination.deletingLastPathComponent()
        let prefix = destination.lastPathComponent + ".part-"
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for item in items where item.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(item))
        }
    }

    /// Maps transport and filesystem failures to package errors: timeouts
    /// become `.timedOut`, everything else `.bridgeFailed` naming the URL.
    /// `XrayError` and cancellation pass through. URLs are host-plus-path
    /// only.
    private static func downloadError(_ error: Error, url: URL) -> Error {
        let shown = (url.host ?? "") + url.path
        if error is CancellationError { return error }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return CancellationError()
            case .timedOut:
                return XrayError.timedOut("download of \(shown.isEmpty ? "geo database" : shown) timed out")
            default:
                return XrayError.bridgeFailed(
                    "download of \(shown.isEmpty ? "geo database" : shown) failed: \(urlError.localizedDescription)")
            }
        }
        if error is XrayError { return error }
        return XrayError.bridgeFailed(
            "download of \(shown.isEmpty ? "geo database" : shown) failed: \(error.localizedDescription)")
    }
}

/// Fail-fast check for geo databases a configuration depends on. Runs
/// during `XraySession.build` / `validate` / `start`; disable with
/// `XraySessionOptions.geoCheck`. Plain domains and IPs never require a
/// database.
public enum XrayGeoAssets: Sendable {
    /// Directory lookup mirroring the engine search: document `env`, then
    /// process environment, dotted spelling before underscore, then fixed
    /// fallbacks. The executable directory is appended only when nothing
    /// else named a directory.
    static func candidateDirectories(env: XrayJSONObject?) -> [String] {
        var directories: [String] = []
        // Dotted spelling before underscore, matching engine lookup order.
        for key in ["xray.location.asset", "XRAY_LOCATION_ASSET"] {
            if let asset = env?[key]?.stringValue, !asset.isEmpty, !directories.contains(asset) {
                directories.append(asset)
            }
            if let value = getenv(key).map({ String(cString: $0) }), !value.isEmpty, !directories.contains(value) {
                directories.append(value)
            }
        }
        // Recorded before fixed fallbacks are appended.
        let hasEnvSource = !directories.isEmpty
        for fixed in ["/usr/local/share/xray", "/usr/share/xray", "/opt/share/xray"] where !directories.contains(fixed) {
            directories.append(fixed)
        }
        // Only when nothing else named a directory.
        if !hasEnvSource,
           let executable = Bundle.main.executableURL?.deletingLastPathComponent().path,
           !executable.isEmpty,
           !directories.contains(executable) {
            directories.append(executable)
        }
        return directories
    }

    /// Walks a subtree collecting geo references. Both keys and values are
    /// considered, since `hosts` objects carry references as keys.
    static func referenced(in config: XrayJSONObject) -> [XrayGeoDatabase] {
        collected(in: config).names.compactMap(XrayGeoDatabase.init)
    }

    /// External data files named by `ext:` references, sorted.
    static func referencedExternalFiles(in config: XrayJSONObject) -> [String] {
        collected(in: config).files.sorted()
    }

    /// Single walk over routing and dns sections, gathering names and files.
    private static func collected(in config: XrayJSONObject) -> (names: Set<String>, files: Set<String>) {
        var names: Set<String> = []
        var files: Set<String> = []
        for section in ["routing", "dns"] {
            collect(from: config[section], into: &names, files: &files)
        }
        return (names, files)
    }

    /// Database name in strings like `"geosite:category-ads"`.
    private static func database(named text: String) -> String? {
        for database in ["geosite", "geoip"] where text.hasPrefix("\(database):") {
            return database
        }
        return nil
    }

    /// Data file in an `ext:` reference. An empty filename is kept as `""`
    /// so the gate rejects it. Filenames with several colons split at the
    /// last one; avoid colons in `ext:` filenames.
    static func externalFile(named text: String) -> String? {
        guard text.hasPrefix("ext:") else { return nil }
        let rest = String(text.dropFirst(4))
        if let last = rest.lastIndex(of: ":") {
            return String(rest[..<last])
        }
        return rest.isEmpty ? "" : rest
    }

    private static func collect(from value: XrayJSONValue?, into names: inout Set<String>, files: inout Set<String>) {
        switch value {
        case .string(let text):
            if let named = database(named: text) {
                names.insert(named)
            } else if let file = externalFile(named: text) {
                files.insert(file)
            }
        case .array(let items):
            for item in items {
                collect(from: item, into: &names, files: &files)
            }
        case .object(let entries):
            for (key, entry) in entries {
                if let named = database(named: key) {
                    names.insert(named)
                } else if let file = externalFile(named: key) {
                    files.insert(file)
                }
                collect(from: entry, into: &names, files: &files)
            }
        default:
            break
        }
    }

    /// Verifies every referenced database exists and parses. Throws
    /// `XrayError.geoAssets` naming the database and every directory
    /// searched. Cannot catch a swapped pair; keep filenames straight.
    static func check(referenced databases: [XrayGeoDatabase], env: XrayJSONObject?) throws {
        guard !databases.isEmpty else { return }
        let directories = candidateDirectories(env: env)
        for database in databases {
            var searched: [String] = []
            var found = false
            for directory in directories {
                let path = (directory as NSString).appendingPathComponent("\(database.rawValue).dat")
                searched.append(path)
                if verify(at: path) {
                    found = true
                    break
                }
            }
            guard found else {
                throw XrayError.geoAssets("""
                the configuration references '\(database.rawValue)' but no readable \(database.rawValue).dat was found at: \
                \(searched.joined(separator: ", ")). Download the database with XrayGeoDownloader into one of those \
                directories, or pass xray.location.asset through XraySessionOptions.environment.
                """)
            }
        }
    }

    /// Verifies every `ext:`-referenced file exists and reads like a
    /// database. Bare filenames search candidate directories; absolute
    /// paths are checked where they point.
    static func check(externalFiles files: [String], env: XrayJSONObject?) throws {
        guard !files.isEmpty else { return }
        let directories = candidateDirectories(env: env)
        for file in files {
            guard !file.isEmpty else {
                throw XrayError.geoAssets(
                    "the configuration references an 'ext:' entry with no filename (e.g. 'ext::tag'): put the data filename between the colons"
                )
            }
            if file.hasPrefix("/") {
                guard verify(at: file) else {
                    throw XrayError.geoAssets("the configuration references external data file '\(file)' but it is not a readable file there")
                }
                continue
            }
            var searched: [String] = []
            var found = false
            for directory in directories {
                let path = (directory as NSString).appendingPathComponent(file)
                searched.append(path)
                if verify(at: path) {
                    found = true
                    break
                }
            }
            guard found else {
                throw XrayError.geoAssets("""
                the configuration references external data file '\(file)' but no readable copy was found at: \
                \(searched.joined(separator: ", ")). Place a copy of it in one of those directories \
                (external files are not downloadable), or pass its folder through xray.location.asset.
                """)
            }
        }
    }

    /// A database counts as readable when it exists and opens with tag
    /// `0x0A` followed by a varint length the file holds. Both files share
    /// the framing, so this cannot catch a swapped pair.
    static func verify(at path: String) -> Bool {
        guard let file = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? file.close() }
        let header = file.readData(ofLength: 12)
        guard header.count >= 2, header[header.startIndex] == 0x0A else { return false }
        // Parse the varint length after the tag. Every shift and addition
        // is overflow-checked and fails closed.
        var length = 0
        var shift = 0
        var index = header.startIndex + 1
        var lengthBytes = 0
        while index < header.endIndex, lengthBytes < 10 {
            let byte = header[index]
            let chunk = Int(byte & 0x7F)
            if chunk != 0 {
                // Shifting by `shift` is safe only when both fit in an Int.
                let need = Int.bitWidth - chunk.leadingZeroBitCount
                guard shift + need <= Int.bitWidth else { return false }
                length |= chunk << shift
            }
            shift += 7
            lengthBytes += 1
            index += 1
            if byte & 0x80 == 0 {
                guard length > 0 else { return false }
                let rest = header.count - (index - header.startIndex)
                if rest >= length { return true }
                // Header too short: fall back to the file size.
                let (head, headOverflow) = 1.addingReportingOverflow(lengthBytes)
                let (total, totalOverflow) = head.addingReportingOverflow(length)
                guard !headOverflow, !totalOverflow,
                      let size = try? file.seekToEnd(),
                      size >= UInt64(total) else { return false }
                return true
            }
        }
        return false
    }
}

extension Xray {

    /// Writes a human-readable inventory of a database file next to it at
    /// `<directory>/<database>.json`. Returns that file URL.
    public func writeGeoInventory(
        database: String,
        kind: XrayGeoDatabase,
        in directory: URL
    ) throws -> URL {
        try GeoCalls.writeInventory(database: database, kind: kind, directory: directory)
    }
}

/// Fetches `geoip.dat` / `geosite.dat` into a directory, concurrently, with
/// combined progress.
///
/// ```swift
/// let downloader = Xray.shared.geoDownloader()
/// try await downloader.download(into: dataDir) { print($0) }
/// ```

/// Holds the in-flight download task for cooperative cancellation.
private final class DownloadTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _task: URLSessionTask?

    var task: URLSessionTask? {
        get { lock.withLock { _task } }
        set { lock.withLock { _task = newValue } }
    }
}

/// Averages per-file fractions into one number. Thread-safe.
private final class ProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var ip: Double = 0
    private var site: Double = 0
    private let report: ((Double) -> Void)?

    init(report: ((Double) -> Void)?) {
        self.report = report
    }

    func setIP(_ fraction: Double) {
        update(ip: fraction, site: nil)
    }

    func setSite(_ fraction: Double) {
        update(ip: nil, site: fraction)
    }

    private func update(ip: Double?, site: Double?) {
        lock.lock()
        if let ip { self.ip = ip }
        if let site { self.site = site }
        let total = (self.ip + self.site) / 2
        // Report on 1% movement and always on completion.
        let shouldReport = total >= 1.0 || abs(total - lastReported) >= 0.01
        if shouldReport { lastReported = total }
        lock.unlock()
        if shouldReport { report?(total) }
    }
    private var lastReported: Double = 0
}

// MARK: - Geo asset gate

// Value factory for the geo downloader.
extension Xray {
    public func geoDownloader(geoIPURL: URL? = nil, geoSiteURL: URL? = nil) -> XrayGeoDownloader {
        XrayGeoDownloader(geoIPURL: geoIPURL, geoSiteURL: geoSiteURL)
    }
}

// Asset bootstrapping: fetch only what the launch needs.
extension Xray {
    /// Ensures needed geo databases are present and readable in
    /// `directory`, downloading only what is missing or corrupt, then
    /// returns the directory. A given config that does not parse throws
    /// instead of downloading.
    public func ensureAssets(
        for config: XrayConfig? = nil,
        databases: [XrayGeoDatabase]? = nil,
        in directory: URL,
        geoIPURL: URL? = nil,
        geoSiteURL: URL? = nil
    ) async throws -> URL {
        let needed: [XrayGeoDatabase]
        if let databases {
            needed = databases
        } else if let config {
            guard let document = try? JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8)),
                  let object = document.objectValue else {
                throw XrayError.invalidInput(
                    "ensureAssets could not parse the configuration as JSON: pass databases explicitly or fix the document"
                )
            }
            needed = XrayGeoAssets.referenced(in: object)
        } else {
            needed = [.geosite, .geoip]
        }
        try await geoDownloader().fetchMissing(needed, into: directory, geoIPURL: geoIPURL, geoSiteURL: geoSiteURL)
        return directory
    }

    /// Test seam for `ensureAssets` using your downloader.
    internal func ensureAssets(
        for config: XrayConfig? = nil,
        databases: [XrayGeoDatabase]? = nil,
        in directory: URL,
        downloader: XrayGeoDownloader
    ) async throws -> URL {
        let needed: [XrayGeoDatabase]
        if let databases {
            needed = databases
        } else if let config {
            guard let document = try? JSONDecoder().decode(XrayJSONValue.self, from: Data(config.json.utf8)),
                  let object = document.objectValue else {
                throw XrayError.invalidInput(
                    "ensureAssets could not parse the configuration as JSON: pass databases explicitly or fix the document"
                )
            }
            needed = XrayGeoAssets.referenced(in: object)
        } else {
            needed = [.geosite, .geoip]
        }
        try await downloader.fetchMissing(needed, into: directory)
        return directory
    }
}
