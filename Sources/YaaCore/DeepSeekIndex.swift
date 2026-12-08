import Foundation

/// One child subagent entry recorded in a parent session's `subagentCatalog` projection row.
public struct DeepSeekSubagentEntry: Equatable, Sendable {
    public var id: String
    public var name: String?
    public var label: String?
    public var mode: String?

    public init(id: String, name: String? = nil, label: String? = nil, mode: String? = nil) {
        self.id = id
        self.name = name
        self.label = label
        self.mode = mode
    }
}

/// Resolved parent relationship for a DeepSeek dsh session from `session_projcache`.
public enum DeepSeekParentLink: Equatable, Sendable {
    /// Fold under this top-level root DeepSeek session ID.
    case root(String)
    /// Confirmed subagent (from its own `subagent` descriptor or a live hook hint), whose parent
    /// session has not flushed `subagentCatalog` to disk yet or is no longer present.
    case unresolvedSubagent
}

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
    /// True when the session's own projection cache carries a subagent descriptor.
    public var isSubagent: Bool
    /// Creation label from `rows.subagent.val.identity.label` (cleaner than the truncated first prompt).
    public var subagentLabel: String?
    /// Direct child subagents listed in `rows.subagentCatalog.val.head`.
    public var subagentChildren: [DeepSeekSubagentEntry]

    public init(title: String? = nil, lastPrompt: String? = nil, lastReply: String? = nil,
                turnOpen: Bool? = nil, inputTokens: Int? = nil, outputTokens: Int? = nil,
                cacheReadTokens: Int? = nil, cacheWriteTokens: Int? = nil,
                contextUsed: Int? = nil, contextWindow: Int? = nil,
                hasActiveQuestion: Bool = false, cwd: String? = nil,
                createdAt: Date? = nil, modifiedAt: Date? = nil,
                isSubagent: Bool = false, subagentLabel: String? = nil,
                subagentChildren: [DeepSeekSubagentEntry] = []) {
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
        self.isSubagent = isSubagent
        self.subagentLabel = subagentLabel
        self.subagentChildren = subagentChildren
    }

    public var totalTokens: Int {
        (inputTokens ?? 0) + (outputTokens ?? 0) + (cacheReadTokens ?? 0) + (cacheWriteTokens ?? 0)
    }
}

/// Read-only, mtime-cached lookup of DeepSeek dsh conversation metadata from
/// `~/.dsh/storages/session_projcache/sessions/<id>.json`.
public final class DeepSeekIndex: @unchecked Sendable {
    /// Synthetic `parentId` assigned to a confirmed DeepSeek subagent while its parent's
    /// `subagentCatalog` has not flushed to disk yet (or no longer exists). Upgraded to the real
    /// root parent key as soon as the parent catalog is seen.
    public static let unresolvedParentKey = "deepseek:__subagent__"

    private static let catalogTTL: TimeInterval = 2.0
    private static let maxKnownSubagents = 2048

    private struct Stamp: Equatable {
        var mtime: Date
        var size: Int
    }

    private struct Entry {
        var stamp: Stamp
        var summary: DeepSeekSummary?
    }

    private struct CatalogCache {
        var checkedAt: Date
        var fileStamps: [String: Stamp]
        var parentOf: [String: String]
        var childMeta: [String: DeepSeekSubagentEntry]
        var subagentIds: Set<String>
    }

    private let ioLock = NSLock()
    private let lock = NSLock()
    private var cache: [String: Entry] = [:]
    private var catalogCaches: [String: CatalogCache] = [:]
    private var knownSubagents: [String] = []
    private var knownSubagentSet: Set<String> = []

    public init() {}

    public static func sessionsDir(home: URL = Paths.home()) -> URL {
        home.appendingPathComponent(".dsh/storages/session_projcache/sessions")
    }

    private static func canonicalDir(_ dir: URL) -> URL {
        dir.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Remembers a session ID known from a live hook (e.g. legacy `SubagentStart` where
    /// `session_id == agent_id`) to be a subagent, even before `session_projcache` flushes.
    public func markKnownSubagent(_ sessionId: String) {
        guard Self.isSafeSessionId(sessionId) else { return }
        lock.withLock {
            guard knownSubagentSet.insert(sessionId).inserted else { return }
            knownSubagents.append(sessionId)
            if knownSubagents.count > Self.maxKnownSubagents {
                let evicted = knownSubagents.removeFirst()
                knownSubagentSet.remove(evicted)
            }
        }
    }

    /// Preferred display title for a DeepSeek session: subagents prefer their descriptor / catalog
    /// label or name over the auto-truncated prompt title.
    public static func preferredTitle(summary: DeepSeekSummary?,
                                      catalogEntry: DeepSeekSubagentEntry?,
                                      isSubagent: Bool) -> String? {
        if isSubagent || summary?.isSubagent == true {
            return summary?.subagentLabel ?? catalogEntry?.label ?? catalogEntry?.name ?? summary?.title
        }
        return summary?.title
    }

    public func summaries(for sessionIds: [String], home: URL = Paths.home()) -> [String: DeepSeekSummary] {
        summaries(for: sessionIds, in: Self.sessionsDir(home: home))
    }

    public func summaries(for sessionIds: [String], in dir: URL) -> [String: DeepSeekSummary] {
        let unique = Array(Set(sessionIds.filter(Self.isSafeSessionId)))
        guard !unique.isEmpty else { return [:] }
        let canonDir = Self.canonicalDir(dir)
        return ioLock.withLock {
            var out: [String: DeepSeekSummary] = [:]
            var changedAny = false
            for sid in unique {
                let file = canonDir.appendingPathComponent("\(sid).json").resolvingSymlinksInPath().standardizedFileURL
                guard let stamp = Self.fileStamp(for: file) else {
                    let removed = lock.withLock { cache.removeValue(forKey: file.path) != nil }
                    if removed { changedAny = true }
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
                changedAny = true
                if let parsed { out[sid] = parsed }
            }
            if changedAny {
                // Let the next catalog lookup rebuild its lightweight parent map from the warmed cache.
                lock.withLock { catalogCaches[canonDir.path]?.checkedAt = .distantPast }
            }
            return out
        }
    }

    /// Memory-only lookup against the already-populated catalog cache and live hook hints.
    /// Safe for `@MainActor` hot paths: never performs disk I/O or waits on `ioLock`.
    public func cachedParentLink(for sessionId: String, home: URL = Paths.home()) -> DeepSeekParentLink? {
        cachedParentLink(for: sessionId, in: Self.sessionsDir(home: home))
    }

    public func cachedParentLink(for sessionId: String, in dir: URL) -> DeepSeekParentLink? {
        guard Self.isSafeSessionId(sessionId) else { return nil }
        let dirKey = Self.canonicalDir(dir).path
        let (snap, hinted) = lock.withLock { (catalogCaches[dirKey], knownSubagentSet.contains(sessionId)) }
        if let snap {
            if let root = Self.walkRoot(from: sessionId, parentOf: snap.parentOf), root != sessionId {
                return .root(root)
            }
            if snap.subagentIds.contains(sessionId) {
                return .unresolvedSubagent
            }
        }
        return hinted ? .unresolvedSubagent : nil
    }

    /// Refreshes the directory-wide `subagentCatalog` parent map (reusing per-file mtime/size stamps
    /// so unchanged files require no JSON parsing).
    public func refreshCatalog(home: URL = Paths.home()) {
        _ = catalogSnapshot(in: Self.sessionsDir(home: home), useCache: false)
    }

    public func refreshCatalog(in dir: URL) {
        _ = catalogSnapshot(in: dir, useCache: false)
    }

    /// Resolves `sessionId`'s root folding parent (walking multi-hop `subagentCatalog` chains),
    /// or `.unresolvedSubagent` when `sessionId` is known to be a subagent whose parent catalog
    /// is not on disk yet. Returns `nil` for top-level sessions (including ordinary user forks).
    public func parentLink(for sessionId: String, home: URL = Paths.home(),
                           useCache: Bool = true) -> DeepSeekParentLink? {
        parentLink(for: sessionId, in: Self.sessionsDir(home: home), useCache: useCache)
    }

    public func parentLink(for sessionId: String, in dir: URL,
                           useCache: Bool = true) -> DeepSeekParentLink? {
        guard Self.isSafeSessionId(sessionId) else { return nil }
        let snap = catalogSnapshot(in: dir, useCache: useCache)
        if let root = Self.walkRoot(from: sessionId, parentOf: snap.parentOf), root != sessionId {
            return .root(root)
        }
        let hinted = lock.withLock { knownSubagentSet.contains(sessionId) }
        if hinted || snap.subagentIds.contains(sessionId) {
            return .unresolvedSubagent
        }
        return nil
    }

    /// Returns the parent `subagentCatalog` metadata (`name`, `label`, `mode`) for `sessionId`, if any.
    public func subagentEntry(for sessionId: String, home: URL = Paths.home(),
                              useCache: Bool = true) -> DeepSeekSubagentEntry? {
        subagentEntry(for: sessionId, in: Self.sessionsDir(home: home), useCache: useCache)
    }

    public func subagentEntry(for sessionId: String, in dir: URL,
                              useCache: Bool = true) -> DeepSeekSubagentEntry? {
        guard Self.isSafeSessionId(sessionId) else { return nil }
        return catalogSnapshot(in: dir, useCache: useCache).childMeta[sessionId]
    }

    private static func walkRoot(from sessionId: String, parentOf: [String: String]) -> String? {
        var cur = sessionId
        var seen: Set<String> = [cur]
        for _ in 0..<16 {
            guard let next = parentOf[cur], !next.isEmpty else {
                return cur == sessionId ? nil : cur
            }
            // A cycle has no root: refuse to emit a cyclic parent link.
            guard seen.insert(next).inserted else { return nil }
            cur = next
        }
        return nil
    }

    private func catalogSnapshot(in dir: URL, useCache: Bool) -> CatalogCache {
        let canonDir = Self.canonicalDir(dir)
        let dirKey = canonDir.path
        if useCache, let hit = lock.withLock({ catalogCaches[dirKey] }),
           Date().timeIntervalSince(hit.checkedAt) < Self.catalogTTL {
            return hit
        }

        // Serialize directory scans so a slower build can never overwrite a newer snapshot or prune
        // files added while it was running. Lock ordering: always `ioLock` before `lock`.
        return ioLock.withLock {
            let now = Date()
            if useCache, let hit = lock.withLock({ catalogCaches[dirKey] }),
               now.timeIntervalSince(hit.checkedAt) < Self.catalogTTL {
                return hit
            }

            let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: canonDir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
            )) ?? []

            var stamps: [String: Stamp] = [:]
            var files: [(sid: String, url: URL, stamp: Stamp)] = []
            for rawURL in urls where rawURL.pathExtension == "json" {
                let sid = rawURL.deletingPathExtension().lastPathComponent
                let url = rawURL.resolvingSymlinksInPath().standardizedFileURL
                guard Self.isSafeSessionId(sid),
                      let rv = try? url.resourceValues(forKeys: Set(keys)),
                      let mtime = rv.contentModificationDate,
                      let size = rv.fileSize else { continue }
                let stamp = Stamp(mtime: mtime, size: size)
                stamps[url.path] = stamp
                files.append((sid, url, stamp))
            }

            if let prev = lock.withLock({ catalogCaches[dirKey] }), prev.fileStamps == stamps {
                var refreshed = prev
                refreshed.checkedAt = now
                lock.withLock { catalogCaches[dirKey] = refreshed }
                return refreshed
            }

            var parentOf: [String: String] = [:]
            var childMeta: [String: DeepSeekSubagentEntry] = [:]
            var subagentIds: Set<String> = []

            // Parse only files whose (mtime, size) is new or changed.
            for item in files {
                let summary: DeepSeekSummary?
                if let hit = lock.withLock({ cache[item.url.path] }), hit.stamp == item.stamp {
                    summary = hit.summary
                } else if let data = try? Data(contentsOf: item.url) {
                    var parsed = Self.parse(data)
                    parsed?.modifiedAt = item.stamp.mtime
                    lock.withLock { cache[item.url.path] = Entry(stamp: item.stamp, summary: parsed) }
                    summary = parsed
                } else {
                    summary = nil
                }
                guard let summary else { continue }
                if summary.isSubagent {
                    subagentIds.insert(item.sid)
                }
                for child in summary.subagentChildren where child.id != item.sid {
                    parentOf[child.id] = item.sid
                    childMeta[child.id] = child
                }
            }

            // Prune cache entries for files removed from this directory.
            let prefix = dirKey.hasSuffix("/") ? dirKey : dirKey + "/"
            lock.withLock {
                for path in Array(cache.keys) where path.hasPrefix(prefix) && stamps[path] == nil {
                    cache.removeValue(forKey: path)
                }
            }

            let built = CatalogCache(
                checkedAt: now,
                fileStamps: stamps,
                parentOf: parentOf,
                childMeta: childMeta,
                subagentIds: subagentIds
            )
            lock.withLock { catalogCaches[dirKey] = built }
            return built
        }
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

        let inherited = safeNonNegInt(record["identity"]?["inheritedEventCount"]) ?? 0
        let subIdentity = rows["subagent"]?["val"]?["identity"]
        let hasIdentity = subIdentity?.object != nil
        let descSeq = safeNonNegInt(subIdentity?["seq"])
        let descriptorSeen = rows["subagentTiming"]?["val"]?["descriptorSeen"]?.bool == true
        // User forks of a subagent inherit the source's `subagent/descriptor` at `seq < inheritedEventCount`;
        // match dsh's `session.isOwnSeq(identity.seq)` rule so ordinary user forks stay top-level.
        let hasOwnIdentity = hasIdentity && (descSeq.map { $0 >= inherited } ?? (inherited == 0))
        let hasOwnTiming = descriptorSeen && inherited == 0 && !hasIdentity
        let isSubagent = hasOwnIdentity || hasOwnTiming
        let subagentLabel = isSubagent ? TranscriptPeek.clip(cleanString(subIdentity?["label"])) : nil
        let subagentChildren = parseSubagentCatalog(rows["subagentCatalog"]?["val"]?["head"])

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
            createdAt: createdAt,
            isSubagent: isSubagent,
            subagentLabel: subagentLabel,
            subagentChildren: subagentChildren
        )
        return summary == DeepSeekSummary() ? nil : summary
    }

    /// Walks dsh's persistent `ChunkedList<SubagentCatalogEvent>` (`head -> previous -> ...`)
    /// and returns catalog entries in insertion order (oldest chunk first).
    private static func parseSubagentCatalog(_ head: JSONValue?) -> [DeepSeekSubagentEntry] {
        var chunks: [[JSONValue]] = []
        var cur = head
        for _ in 0..<128 {
            guard let node = cur, node.object != nil else { break }
            if let values = node["values"]?.array {
                chunks.append(values)
            }
            cur = node["previous"]
        }
        var out: [DeepSeekSubagentEntry] = []
        var seen: [String: Int] = [:]
        for values in chunks.reversed() {
            for item in values {
                guard let childId = cleanString(item["childId"]), isSafeSessionId(childId) else { continue }
                let entry = DeepSeekSubagentEntry(
                    id: childId,
                    name: cleanString(item["name"]),
                    label: TranscriptPeek.clip(cleanString(item["label"])),
                    mode: cleanString(item["mode"])
                )
                if let idx = seen[childId] {
                    out[idx] = entry
                } else {
                    seen[childId] = out.count
                    out.append(entry)
                }
            }
        }
        return out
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
