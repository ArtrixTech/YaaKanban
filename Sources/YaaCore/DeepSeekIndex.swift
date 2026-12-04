import Foundation

/// Metadata read from DeepSeek dsh's per-session projection cache
/// (`~/.dsh/storages/session_projcache/sessions/<sessionId>.json`).
public struct DeepSeekSummary: Equatable, Sendable {
    public var title: String?
    public var lastPrompt: String?
    public var lastReply: String?
    public var turnOpen: Bool?
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var cacheReadTokens: Int?
    public var cacheWriteTokens: Int?
    public var contextUsed: Int?
    public var contextWindow: Int?
    public var hasActiveQuestion: Bool
    public var cwd: String?
    public var createdAt: Date?
    public var modifiedAt: Date?

    public init(title: String? = nil, lastPrompt: String? = nil, lastReply: String? = nil,
                turnOpen: Bool? = nil, inputTokens: Int? = nil, outputTokens: Int? = nil,
                cacheReadTokens: Int? = nil, cacheWriteTokens: Int? = nil,
                contextUsed: Int? = nil, contextWindow: Int? = nil,
                hasActiveQuestion: Bool = false, cwd: String? = nil,
                createdAt: Date? = nil, modifiedAt: Date? = nil) {
        self.title = title
        self.lastPrompt = lastPrompt
        self.lastReply = lastReply
        self.turnOpen = turnOpen
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.contextUsed = contextUsed
        self.contextWindow = contextWindow
        self.hasActiveQuestion = hasActiveQuestion
        self.cwd = cwd
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
    }

    public var totalTokens: Int {
        (inputTokens ?? 0) + (outputTokens ?? 0) + (cacheReadTokens ?? 0) + (cacheWriteTokens ?? 0)
    }
}

/// Read-only, mtime-cached lookup of DeepSeek dsh conversation metadata from
/// `~/.dsh/storages/session_projcache/sessions/<id>.json`.
public final class DeepSeekIndex: @unchecked Sendable {
    private struct Stamp: Equatable {
        var mtime: Date
        var size: Int
    }

    private struct Entry {
        var stamp: Stamp
        var summary: DeepSeekSummary?
    }

    private let lock = NSLock()
    private var cache: [String: Entry] = [:]

    public init() {}

    public static func sessionsDir(home: URL = Paths.home()) -> URL {
        home.appendingPathComponent(".dsh/storages/session_projcache/sessions")
    }

    public func summaries(for sessionIds: [String], home: URL = Paths.home()) -> [String: DeepSeekSummary] {
        summaries(for: sessionIds, in: Self.sessionsDir(home: home))
    }

    public func summaries(for sessionIds: [String], in dir: URL) -> [String: DeepSeekSummary] {
        let unique = Array(Set(sessionIds.filter(Self.isSafeSessionId)))
        guard !unique.isEmpty else { return [:] }
        var out: [String: DeepSeekSummary] = [:]
        for sid in unique {
            let file = dir.appendingPathComponent("\(sid).json")
            guard let stamp = Self.fileStamp(for: file) else {
                lock.withLock { _ = cache.removeValue(forKey: file.path) }
                continue
            }
            if let hit = lock.withLock({ cache[file.path] }), hit.stamp == stamp {
                if let s = hit.summary { out[sid] = s }
                continue
            }
            guard let data = try? Data(contentsOf: file) else { continue }
            var parsed = Self.parse(data)
            parsed?.modifiedAt = stamp.mtime
            lock.withLock { cache[file.path] = Entry(stamp: stamp, summary: parsed) }
            if let parsed { out[sid] = parsed }
        }
        return out
    }

    public static func parse(_ data: Data) -> DeepSeekSummary? {
        guard let root = JSONValue.parse(data),
              let record = root["record"],
              let rows = record["rows"] else { return nil }

        let title = TranscriptPeek.clip(cleanString(rows["title"]?["val"]))
        let cwd = cleanString(record["identity"]?["cwd"])
        let createdAt: Date? = {
            guard let n = record["identity"]?["createdAt"]?.number, n.isFinite, n > 0 else { return nil }
            let seconds = n > 100_000_000_000 ? n / 1000.0 : n
            return Date(timeIntervalSince1970: seconds)
        }()

        let turnOpen: Bool? = {
            if let tb = rows["turnBoundary"]?["val"], tb.object != nil {
                return tb["openTurnStartSeq"] != nil && tb["openTurnStartSeq"] != .null
            }
            if let open = rows["approvalState"]?["val"]?["turnOpen"]?.bool {
                return open
            }
            return nil
        }()

        var lastPrompt: String?
        var lastReply: String?
        if let outline = rows["turnOutline"]?["val"] {
            let turns = outline["turns"]?.array ?? []
            if let lastTurn = turns.last {
                lastPrompt = TranscriptPeek.clip(cleanString(lastTurn["prompt"]))
                lastReply = TranscriptPeek.clip(cleanString(lastTurn["response"]))
            }
            let draft = TranscriptPeek.clip(cleanString(outline["draft"]))
            if turnOpen == true, let draft {
                lastReply = draft
            } else if lastReply == nil, let draft {
                lastReply = draft
            }
        }

        let totals = rows["tokenUsage"]?["val"]?["totals"]
        let inputTokens = safeNonNegInt(totals?["uncachedInputTokens"])
        let outputTokens = safeNonNegInt(totals?["outputTokens"])
        let cacheReadTokens = safeNonNegInt(totals?["cacheReadTokens"])
        let cacheWriteTokens = safeNonNegInt(totals?["cacheWriteTokens"])

        let pressure = rows["contextPressure"]?["val"]
        let contextUsed = positiveInt(pressure?["pressureTokens"]) ?? positiveInt(pressure?["surfaceTokens"])
        let contextWindow = positiveInt(pressure?["contextWindow"])

        let activeQuestions = rows["userQuestions"]?["val"]?["questions"]?["active"]?.array ?? []
        let summary = DeepSeekSummary(
            title: title,
            lastPrompt: lastPrompt,
            lastReply: lastReply,
            turnOpen: turnOpen,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cacheReadTokens: cacheReadTokens,
            cacheWriteTokens: cacheWriteTokens,
            contextUsed: contextUsed,
            contextWindow: contextWindow,
            hasActiveQuestion: !activeQuestions.isEmpty,
            cwd: cwd,
            createdAt: createdAt
        )
        return summary == DeepSeekSummary() ? nil : summary
    }

    static func isSafeSessionId(_ sid: String) -> Bool {
        !sid.isEmpty && !sid.contains("/") && !sid.contains("\\") && !sid.contains("..")
    }

    private static func fileStamp(for url: URL) -> Stamp? {
        var u = url
        u.removeAllCachedResourceValues()
        guard let rv = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let mtime = rv.contentModificationDate,
              let size = rv.fileSize else { return nil }
        return Stamp(mtime: mtime, size: size)
    }

    private static func cleanString(_ v: JSONValue?) -> String? {
        guard let s = v?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    private static func safeNonNegInt(_ v: JSONValue?) -> Int? {
        guard let n = v?.number, n.isFinite, n >= 0, n < Double(Int.max) else { return nil }
        return Int(n)
    }

    private static func positiveInt(_ v: JSONValue?) -> Int? {
        guard let n = safeNonNegInt(v), n > 0 else { return nil }
        return n
    }
}

/// A live `dsh` Web UI instance recorded by YaaKanban's native Cordis plugin in
/// `~/.dsh/yaakanban/runtime.json` (mode `0600`).
public struct DeepSeekRuntimeInstance: Codable, Equatable, Sendable {
    public var pid: Int32
    public var profile: String
    public var webUrl: String
    public var authenticatedUrl: String?
    public var updatedAt: Double

    public init(pid: Int32, profile: String, webUrl: String, authenticatedUrl: String? = nil, updatedAt: Double = 0) {
        self.pid = pid
        self.profile = profile
        self.webUrl = webUrl
        self.authenticatedUrl = authenticatedUrl
        self.updatedAt = updatedAt
    }

    /// URL suitable for opening in a browser (prefers the launch-token authenticated URL when present).
    public var openURL: URL? {
        for raw in [authenticatedUrl, webUrl].compactMap({ $0 }) {
            guard let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let host = url.host, !host.isEmpty else { continue }
            return url
        }
        return nil
    }
}

/// Reads live `dsh web` server locations written by YaaKanban's native dsh plugin.
public enum DeepSeekRuntime {
    private struct FilePayload: Codable {
        var instances: [String: DeepSeekRuntimeInstance]
    }

    private struct Stamp: Equatable {
        var mtime: Date
        var size: Int
    }

    private struct CacheEntry {
        var checkedAt: Date
        var stamp: Stamp?
        var parsed: [DeepSeekRuntimeInstance]
        var alive: [DeepSeekRuntimeInstance]
    }

    private static let cacheTTL: TimeInterval = 2.0
    private static let cacheLock = NSLock()
    private static nonisolated(unsafe) var cache: [String: CacheEntry] = [:]
    private static nonisolated(unsafe) var fallbackCache: (checkedAt: Date, found: Bool)?

    public static func runtimeURL(home: URL = Paths.home()) -> URL {
        home.appendingPathComponent(".dsh/yaakanban/runtime.json")
    }

    /// Clears the short-lived runtime cache (useful in tests or immediately after modifying runtime.json).
    public static func invalidateCache() {
        cacheLock.withLock {
            cache.removeAll()
            fallbackCache = nil
        }
    }

    public static func loadAlive(home: URL = Paths.home(),
                                 useCache: Bool = true,
                                 isAlive: ((Int32) -> Bool)? = nil) -> [DeepSeekRuntimeInstance] {
        let url = runtimeURL(home: home)
        if let customAlive = isAlive {
            return filterAlive(parseInstances(at: url), isAlive: customAlive)
        }
        let now = Date()
        if useCache, let hit = cacheLock.withLock({ cache[url.path] }),
           now.timeIntervalSince(hit.checkedAt) < cacheTTL {
            return hit.alive
        }
        let stamp = fileStamp(for: url)
        let parsed: [DeepSeekRuntimeInstance]
        if let stamp {
            if let hit = cacheLock.withLock({ cache[url.path] }), hit.stamp == stamp {
                parsed = hit.parsed
            } else {
                parsed = parseInstances(at: url)
            }
        } else {
            parsed = []
        }
        let alive = filterAlive(parsed, isAlive: ProcessUtil.isAlive)
        cacheLock.withLock {
            cache[url.path] = CacheEntry(checkedAt: now, stamp: stamp, parsed: parsed, alive: alive)
        }
        return alive
    }

    /// Returns the live `dsh web` instance matching `pid`, else the freshest alive web instance.
    public static func instance(forPid pid: Int32?, home: URL = Paths.home(),
                                useCache: Bool = true,
                                isAlive: ((Int32) -> Bool)? = nil) -> DeepSeekRuntimeInstance? {
        let alive = loadAlive(home: home, useCache: useCache, isAlive: isAlive)
        if let pid, let exact = alive.first(where: { $0.pid == pid }) { return exact }
        return alive.first(where: { $0.profile == "web" }) ?? alive.first
    }

    public static func hasLiveWebServer(home: URL = Paths.home(),
                                        useCache: Bool = true,
                                        isAlive: ((Int32) -> Bool)? = nil) -> Bool {
        if instance(forPid: nil, home: home, useCache: useCache, isAlive: isAlive) != nil {
            return true
        }
        // When `isAlive` is injected (unit tests), rely strictly on the fixture's runtime.json.
        guard isAlive == nil else { return false }
        let now = Date()
        if useCache, let hit = cacheLock.withLock({ fallbackCache }),
           now.timeIntervalSince(hit.checkedAt) < cacheTTL {
            return hit.found
        }
        let found = ProcessUtil.findListeningDshWeb() != nil
        cacheLock.withLock { fallbackCache = (now, found) }
        return found
    }

    /// Equivalent browser URL prefixes for a `webUrl` (treating loopback forms as interchangeable,
    /// bracketing IPv6 literals for RFC 3986 origins).
    public static func matchingOrigins(for webUrl: String) -> [String] {
        guard let url = URL(string: webUrl), let scheme = url.scheme?.lowercased(),
              let rawHost = url.host?.lowercased(), !rawHost.isEmpty else { return [] }
        let bare = rawHost.hasPrefix("[") && rawHost.hasSuffix("]")
            ? String(rawHost.dropFirst().dropLast())
            : rawHost
        let port = url.port.map { ":\($0)" } ?? ""
        func formatHost(_ h: String) -> String { h.contains(":") ? "[\(h)]" : h }
        var hosts = [bare]
        switch bare {
        case "127.0.0.1":
            hosts.append("localhost")
        case "localhost":
            hosts.append("127.0.0.1")
            hosts.append("::1")
        case "::1":
            hosts.append("localhost")
            hosts.append("127.0.0.1")
        default:
            break
        }
        return hosts.map { "\(scheme)://\(formatHost($0))\(port)" }
    }

    private static func parseInstances(at url: URL) -> [DeepSeekRuntimeInstance] {
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(FilePayload.self, from: data) else { return [] }
        return Array(payload.instances.values)
    }

    private static func filterAlive(_ instances: [DeepSeekRuntimeInstance],
                                    isAlive: (Int32) -> Bool) -> [DeepSeekRuntimeInstance] {
        instances
            .filter { $0.pid > 0 && !$0.webUrl.isEmpty && isAlive($0.pid) }
            .sorted { ($0.updatedAt, $0.pid) > ($1.updatedAt, $1.pid) }
    }

    private static func fileStamp(for url: URL) -> Stamp? {
        var u = url
        u.removeAllCachedResourceValues()
        guard let rv = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let mtime = rv.contentModificationDate,
              let size = rv.fileSize else { return nil }
        return Stamp(mtime: mtime, size: size)
    }
}
