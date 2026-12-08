import Foundation
import YaaCore

/// DeepSeek Harness (`dsh`) loads a home-level Cordis patch layer (`~/.dsh/cordis.patch.yml`)
/// across every profile (`web`, `headless`, `acp`, `desktop`, custom). YaaKanban installs a
/// zero-dependency native ESM Cordis plugin at `~/.dsh/yaakanban/plugin.mjs` and adds a managed
/// `# >>> yaakanban … # <<< yaakanban` entry to `~/.dsh/cordis.patch.yml`. No `pnpm`, no version
/// pinning, no terminal authorization step; a running `dsh web` hot-reloads the change via HMR.
public struct DeepSeekIntegration: Integration {
    public let agent = AgentKind.deepseek
    public init() {}

    static let legacyBundleName = "yaakanban-dsh"
    static let blockStart = "# >>> yaakanban"
    static let blockEnd = "# <<< yaakanban"
    static let legacyEmptyPatch = "# \(PluginSource.markerText) (migrated to native plugin)\n[]\n"

    func dir(_ home: URL) -> URL { home.appendingPathComponent(".dsh/yaakanban") }
    func pluginFile(_ home: URL) -> URL { dir(home).appendingPathComponent("plugin.mjs") }
    func runtimeFile(_ home: URL) -> URL { dir(home).appendingPathComponent("runtime.json") }
    func homePatch(_ home: URL) -> URL { home.appendingPathComponent(".dsh/cordis.patch.yml") }
    func legacyHooksFile(_ home: URL) -> URL { dir(home).appendingPathComponent("hooks.json") }
    func legacyBundle(_ home: URL) -> URL { dir(home).appendingPathComponent("bundle") }

    public func isDetected(home: URL) -> Bool { FileManager.default.fileExists(atPath: home.appendingPathComponent(".dsh").path) }

    public func isInstalled(home: URL) -> Bool {
        let hasPlugin = Installer.read(pluginFile(home))?.contains(PluginSource.marker) ?? false
        let hasPatch = Self.hasManagedBlock(Installer.read(homePatch(home)) ?? "")
        if hasPlugin && hasPatch { return true }
        // Legacy bundle installs count as installed so Settings offers a one-click Update migration.
        return JSONFile.containsOurs(legacyHooksFile(home))
    }

    public var postInstallNote: String? {
        String(localized: "Running dsh web sessions pick up the plugin automatically. Approvals are notify-only.")
    }

    public func plan(install: Bool, home: URL, yaak: String) throws -> [FileChange] {
        var changes: [FileChange] = []

        // 1. Native Cordis plugin (`~/.dsh/yaakanban/plugin.mjs`).
        let pURL = pluginFile(home)
        let pBefore = Installer.read(pURL)
        if let pBefore, !pBefore.contains(PluginSource.marker) {
            throw IntegrationError.refused("\(pURL.path) exists and is not managed by YaaKanban")
        }
        let pAfter = install ? Self.pluginSource(yaak: yaak, runtimePath: runtimeFile(home).path) : nil
        if pBefore != pAfter { changes.append(FileChange(path: pURL, before: pBefore, after: pAfter)) }

        // 2. Home-level Cordis patch (`~/.dsh/cordis.patch.yml`).
        let patchURL = homePatch(home)
        let patchBefore = Installer.read(patchURL)
        let patchIsSymlink = (try? FileManager.default.destinationOfSymbolicLink(atPath: patchURL.path)) != nil
        let block = install ? Self.managedBlock(pluginURL: pURL) : nil
        let patchAfter = try Self.editPatch(patchBefore, block: block, path: patchURL.path, preserveFileWhenEmpty: patchIsSymlink)
        if patchBefore != patchAfter { changes.append(FileChange(path: patchURL, before: patchBefore, after: patchAfter)) }

        // 3. Delete ephemeral runtime.json on uninstall WITHOUT backing it up (it holds live auth tokens).
        if !install {
            let rtURL = runtimeFile(home)
            if let rtBefore = Installer.read(rtURL) {
                changes.append(FileChange(path: rtURL, before: rtBefore, after: nil, backup: false))
            }
        }

        // 4. Migrate / neutralize legacy `@deepseek-ai/dsh-hooks-claude-code` bundle files if present.
        let hooksURL = legacyHooksFile(home)
        if JSONFile.containsOurs(hooksURL), let hBefore = Installer.read(hooksURL) {
            changes.append(FileChange(path: hooksURL, before: hBefore, after: nil))
        }
        let legacyUsers = Self.legacyProfilesWithBundle(home: home)
        let bundleDir = legacyBundle(home)
        let bundlePkg = bundleDir.appendingPathComponent("package.json")
        let bundlePatch = bundleDir.appendingPathComponent("cordis.patch.yml")
        if legacyUsers.isEmpty {
            for url in [bundlePkg, bundlePatch] {
                if let before = Installer.read(url), before.contains(PluginSource.markerText) {
                    changes.append(FileChange(path: url, before: before, after: nil))
                }
            }
        } else {
            // Profiles still reference `yaakanban-dsh` until `dsh plugin remove` completes:
            // empty the bundle patch so the legacy Claude hooks bridge unmounts immediately with no duplicates.
            if let before = Installer.read(bundlePatch), before.contains(PluginSource.markerText), before != Self.legacyEmptyPatch {
                changes.append(FileChange(path: bundlePatch, before: before, after: Self.legacyEmptyPatch))
            }
        }

        return changes
    }

    // MARK: Legacy bundle cleanup

    /// Profiles (`~/.dsh/profiles/<name>/package.json`) that still depend on the legacy `yaakanban-dsh` bundle.
    public static func legacyProfilesWithBundle(home: URL) -> [String] {
        let profiles = home.appendingPathComponent(".dsh/profiles")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: profiles.path)) ?? []
        return names.filter { name in
            let pkg = profiles.appendingPathComponent(name).appendingPathComponent("package.json")
            guard let root = try? JSONFile.load(pkg).root else { return false }
            return (root["dependencies"] as? [String: Any])?[legacyBundleName] != nil
        }.sorted()
    }

    /// Best-effort detachment of the legacy `yaakanban-dsh` bundle from any dsh profile via `dsh plugin remove`,
    /// then deletes the leftover `~/.dsh/yaakanban/bundle` directory once no profile references it.
    /// Bounded with a per-profile timeout so a stuck `pnpm` run can never hang CLI or background threads.
    @discardableResult
    public static func cleanupLegacyBundleProfiles(home: URL, timeoutSeconds: TimeInterval = 20) -> Bool {
        let profiles = legacyProfilesWithBundle(home: home)
        guard !profiles.isEmpty else { return true }
        guard let dsh = findDshBinary(home: home) else { return false }
        var allRemoved = true
        for profile in profiles {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: dsh)
            p.arguments = ["plugin", "--profile", profile, "remove", legacyBundleName]
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = home.path
            env["DSH_HOME"] = home.appendingPathComponent(".dsh").path
            let extra = [
                home.appendingPathComponent(".local/bin").path,
                home.appendingPathComponent(".npm-global/bin").path,
                home.appendingPathComponent(".bun/bin").path,
                home.appendingPathComponent(".volta/bin").path,
                "/opt/homebrew/bin",
                "/usr/local/bin",
            ]
            env["PATH"] = (extra + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
            p.environment = env
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            let ok: Bool = {
                guard (try? p.run()) != nil else { return false }
                let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: killer)
                p.waitUntilExit()
                killer.cancel()
                return p.terminationStatus == 0
            }()
            if !ok { allRemoved = false }
        }
        if allRemoved && legacyProfilesWithBundle(home: home).isEmpty {
            let bundleDir = home.appendingPathComponent(".dsh/yaakanban/bundle")
            let pkg = bundleDir.appendingPathComponent("package.json")
            if Installer.read(pkg)?.contains(PluginSource.markerText) == true {
                try? FileManager.default.removeItem(at: bundleDir)
            }
        }
        return allRemoved
    }

    static func findDshBinary(home: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        var candidates = [".local/bin/dsh", ".npm-global/bin/dsh", ".bun/bin/dsh", ".volta/bin/dsh"]
            .map { home.appendingPathComponent($0).path }
            + ["/opt/homebrew/bin/dsh", "/usr/local/bin/dsh"]
        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                candidates.append(URL(fileURLWithPath: String(dir)).appendingPathComponent("dsh").path)
            }
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: YAML managed block

    static func managedBlock(pluginURL: URL) -> String {
        let spec = PluginSource.jsString(pluginURL.absoluteString)
        return """
        \(blockStart)
        - insert:
            - id: yaakanban
              name: \(spec)
        \(blockEnd)
        """
    }

    static func hasManagedBlock(_ text: String) -> Bool {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard let s = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == blockStart }),
              let e = lines[(s + 1)...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == blockEnd })
        else { return false }
        return e > s
    }

    /// Inserts, updates, or removes the managed `# >>> yaakanban … # <<< yaakanban` block in a
    /// YAML sequence file (`cordis.patch.yml`). Preserves user entries, comments, and an optional
    /// leading `---` marker; refuses CRLF, unmatched markers, explicit `...` document-end markers,
    /// indented top-level sequences, or non-sequence root documents. When `preserveFileWhenEmpty`
    /// is true (e.g. a symlinked dotfile), uninstall writes `[]\n` through the link instead of
    /// deleting it.
    static func editPatch(_ text: String?, block: String?, path: String, preserveFileWhenEmpty: Bool = false) throws -> String? {
        if let text, text.contains("\r\n") {
            throw IntegrationError.refused("\(path) uses CRLF line endings")
        }
        guard let text else {
            return block.map { $0 + "\n" }
        }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }

        let starts = lines.indices.filter { lines[$0].trimmingCharacters(in: .whitespaces) == blockStart }
        let ends = lines.indices.filter { lines[$0].trimmingCharacters(in: .whitespaces) == blockEnd }
        if starts.count != ends.count || starts.count > 1 {
            throw IntegrationError.refused("\(path) has an unmatched YaaKanban marker")
        }
        if let s = starts.first, let e = ends.first {
            guard e > s else { throw IntegrationError.refused("\(path) has an unmatched YaaKanban marker") }
            lines.removeSubrange(s...e)
            // Collapse a single blank separator line we previously inserted before the block.
            if s > 0 && s <= lines.count && lines[s - 1].trimmingCharacters(in: .whitespaces).isEmpty
                && (s == lines.count || lines[s].trimmingCharacters(in: .whitespaces).isEmpty) {
                lines.remove(at: s - 1)
            }
        }

        let isCommentOrBlank: (String) -> Bool = { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return t.isEmpty || t.hasPrefix("#")
        }
        let stripComment: (String) -> String = { line in
            var t = line.trimmingCharacters(in: .whitespaces)
            if let hash = t.firstIndex(of: "#") { t = String(t[..<hash]).trimmingCharacters(in: .whitespaces) }
            return t
        }
        let isEmptyListLine: (String) -> Bool = { stripComment($0) == "[]" }
        let isDocStartLine: (String) -> Bool = { stripComment($0) == "---" }
        let isDocEndLine: (String) -> Bool = { stripComment($0) == "..." }

        var contentIndices = lines.indices.filter { !isCommentOrBlank(lines[$0]) }
        if contentIndices.contains(where: { isDocEndLine(lines[$0]) }) {
            throw IntegrationError.refused("\(path) contains an explicit YAML document-end marker (...)")
        }
        // Optional leading `---` document start marker before any content is valid YAML.
        if let first = contentIndices.first, isDocStartLine(lines[first]) {
            contentIndices.removeFirst()
        }
        if contentIndices.contains(where: { isDocStartLine(lines[$0]) }) {
            throw IntegrationError.refused("\(path) contains multiple YAML documents")
        }

        guard let block else {
            // Uninstall: drop the file if nothing remains (unless symlinked), or keep valid empty `[]`.
            if lines.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                return preserveFileWhenEmpty ? "[]\n" : nil
            }
            while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
            if contentIndices.isEmpty {
                return (lines + ["[]"]).joined(separator: "\n") + "\n"
            }
            return lines.joined(separator: "\n") + "\n"
        }

        // Install / update: replace standalone `[]`, or append after column-0 block sequence items.
        if contentIndices.count == 1 && isEmptyListLine(lines[contentIndices[0]]) {
            lines.remove(at: contentIndices[0])
            contentIndices.removeAll()
        }
        if let first = contentIndices.first {
            // Require column-0 `- ` (or `-`) so appending our column-0 `- insert:` stays valid YAML.
            let raw = lines[first]
            guard raw.hasPrefix("- ") || raw == "-" else {
                throw IntegrationError.refused("\(path) must be a top-level YAML list starting at column 0")
            }
        }
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
        if lines.isEmpty { return block + "\n" }
        // Consistent formatting: no blank line when only comments / `---` precede the block,
        // single blank line separating user YAML items from our managed block.
        if contentIndices.isEmpty {
            return (lines + [block]).joined(separator: "\n") + "\n"
        }
        return (lines + ["", block]).joined(separator: "\n") + "\n"
    }

    // MARK: Native Cordis plugin source

    static func pluginSource(yaak: String, runtimePath: String) -> String {
        """
        \(PluginSource.marker) — `yaak uninstall --agent deepseek` removes this file.
        import { spawn } from "node:child_process"
        import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs"
        import { dirname } from "node:path"

        const YAAK = \(PluginSource.jsString(yaak))
        const RUNTIME_FILE = \(PluginSource.jsString(runtimePath))

        export const name = "yaakanban"

        function isAlive(pid) {
          if (!Number.isInteger(pid) || pid <= 0) return false
          try {
            process.kill(pid, 0)
            return true
          } catch (err) {
            return err && err.code === "EPERM"
          }
        }

        function updateRuntime(entry) {
          try {
            let data = { instances: {} }
            let existed = false
            try {
              const parsed = JSON.parse(readFileSync(RUNTIME_FILE, "utf8"))
              if (parsed && typeof parsed === "object" && parsed.instances && typeof parsed.instances === "object") {
                data = parsed
                existed = true
              }
            } catch {}
            const pidKey = String(process.pid)
            if (!entry && (!existed || !(pidKey in data.instances))) return
            for (const key of Object.keys(data.instances)) {
              if (!isAlive(Number(key))) delete data.instances[key]
            }
            if (entry) data.instances[pidKey] = entry
            else delete data.instances[pidKey]
            mkdirSync(dirname(RUNTIME_FILE), { recursive: true })
            const tmp = `${RUNTIME_FILE}.${process.pid}.tmp`
            writeFileSync(tmp, JSON.stringify(data, null, 2) + "\\n", { mode: 0o600 })
            renameSync(tmp, RUNTIME_FILE)
          } catch {}
        }

        function blocksToText(content) {
          if (!Array.isArray(content)) return ""
          return content
            .filter(b => b && b.type === "text" && typeof b.text === "string")
            .map(b => b.text)
            .join("\\n")
            .trim()
        }

        function parseArgs(raw) {
          if (typeof raw !== "string") return raw ?? {}
          try { return JSON.parse(raw) } catch { return { raw } }
        }

        function runYaak(event, payload) {
          return new Promise((resolve) => {
            let done = false
            const finish = () => { if (!done) { done = true; clearTimeout(timer); resolve() } }
            const timer = setTimeout(finish, 2500)
            timer.unref?.()
            try {
              const p = spawn(YAAK, ["hook", "deepseek", event], {
                stdio: ["pipe", "ignore", "ignore"],
                env: { ...process.env, YAAK_AGENT_PID: String(process.pid) },
              })
              p.on("error", finish)
              p.on("close", finish)
              p.stdin.on("error", () => {})
              p.stdin.end(JSON.stringify(payload))
            } catch {
              finish()
            }
          })
        }

        export function apply(ctx) {
          let chain = Promise.resolve()
          const send = (event, payload) => {
            const body = { ...payload, ts: Date.now() }
            chain = chain.then(() => runYaak(event, body)).catch(() => {})
          }

          const MAX_PARENT_CACHE = 2048
          const parentOf = new Map()
          const subagentLabels = new Map()
          const toolNames = new Map()
          const sessionToolIds = new Map()
          const lastReply = new Map()
          const approvalPolicy = new Map()

          const rememberParent = (childId, parentId) => {
            if (!childId || !parentId || childId === parentId) return
            if (parentOf.has(childId)) parentOf.delete(childId)
            parentOf.set(childId, parentId)
            if (parentOf.size > MAX_PARENT_CACHE) {
              const oldest = parentOf.keys().next().value
              if (oldest !== undefined) parentOf.delete(oldest)
            }
          }

          const rememberSubagentLabel = (childId, label) => {
            if (!childId || typeof label !== "string") return
            const clean = label.trim()
            if (!clean) return
            if (subagentLabels.has(childId)) subagentLabels.delete(childId)
            subagentLabels.set(childId, clean)
            if (subagentLabels.size > MAX_PARENT_CACHE) {
              const oldest = subagentLabels.keys().next().value
              if (oldest !== undefined) subagentLabels.delete(oldest)
            }
          }

          const directParentOf = (id) => {
            const cached = parentOf.get(id)
            if (cached) return cached
            try {
              const h = ctx.get("sessions")?.get?.(id)?.header
              if (h?.origin === "subagent" && h.parentSession && h.parentSession !== id) {
                rememberParent(id, h.parentSession)
                return h.parentSession
              }
            } catch {}
            return undefined
          }

          const rootOf = (id) => {
            let cur = id
            const seen = new Set([cur])
            for (let i = 0; i < 16; i++) {
              const p = directParentOf(cur)
              if (!p || seen.has(p)) break
              seen.add(p)
              cur = p
            }
            try {
              const agents = ctx.get("agents")
              const liveAgent = agents?.get?.(cur) ?? agents?.get?.(id)
              const treeRoot = liveAgent && ctx.get("subagents")?.rootOf?.(liveAgent)?.id
              if (treeRoot && treeRoot !== cur && !seen.has(treeRoot)) {
                rememberParent(cur, treeRoot)
                cur = treeRoot
              }
            } catch {}
            return cur
          }

          const targetOf = (session) => {
            const sid = session?.header?.id
            if (!sid) return null
            if (session.header?.origin === "subagent" && session.header?.parentSession) {
              rememberParent(sid, session.header.parentSession)
            }
            const isSub = session.header?.origin === "subagent" || parentOf.has(sid)
            if (!isSub) return { sessionId: sid, subagentId: undefined, isSubagent: false }
            const root = rootOf(sid)
            // Never leak an unparented subagent as a standalone top-level card.
            if (!root || root === sid) return null
            return { sessionId: root, subagentId: sid, isSubagent: true }
          }

          const cwdOf = (session) => {
            try {
              const wd = ctx.get("workingDirectory")?.get?.(session)
              if (typeof wd === "string" && wd) return wd
            } catch {}
            return session?.header?.cwd || process.cwd()
          }

          const effectiveApprovalPolicy = (sid) => {
            if (approvalPolicy.has(sid)) return approvalPolicy.get(sid)
            try {
              const cfg = ctx.get("approval")?.config?.policy
              if (cfg === "never" || cfg === "ask") return cfg
            } catch {}
            return "ask"
          }

          const cleanupSession = (sid) => {
            if (!sid) return
            // Keep parentOf across disposal (bounded by MAX_PARENT_CACHE) so resumed continuable
            // subagents and nested grandchildren still resolve to their root session.
            lastReply.delete(sid)
            approvalPolicy.delete(sid)
            const ids = sessionToolIds.get(sid)
            if (ids) {
              for (const cid of ids) toolNames.delete(cid)
              sessionToolIds.delete(sid)
            }
          }

          ctx.inject(["webApp"], (webCtx) => {
            // Only register runtime.json lifecycle when the webApp surface is actually mounted.
            webCtx.effect(() => () => updateRuntime(null))
            try {
              const webUrl = webCtx.webApp.getAdvertisedUrl()
              const profile = webCtx.get("profileContext")?.name ?? "web"
              updateRuntime({ pid: process.pid, profile, webUrl, updatedAt: Date.now() })
              webCtx.inject(["connection"], (connCtx) => {
                try {
                  const authenticatedUrl = connCtx.connection.authenticatedUrl(webUrl)
                  updateRuntime({ pid: process.pid, profile, webUrl, authenticatedUrl, updatedAt: Date.now() })
                } catch {}
              })
            } catch {}
          })

          ctx.on("agent/created", ({ agent }) => {
            try {
              const t = targetOf(agent?.session)
              if (!t || t.isSubagent) return
              send("session_start", { session_id: t.sessionId, cwd: cwdOf(agent.session) })
            } catch {}
          })

          ctx.on("session/disposed", (session) => {
            try { cleanupSession(session?.header?.id) } catch {}
          })

          ctx.on("subagent/start", (info) => {
            try {
              if (!info?.id || !info?.parentSessionId) return
              rememberParent(info.id, info.parentSessionId)
              const root = rootOf(info.id)
              if (root && root !== info.id) {
                let label = subagentLabels.get(info.id)
                if (!label) {
                  try {
                    const child = ctx.get("agents")?.get?.(info.id)
                    const selfName = child && ctx.get("subagents")?.namesOf?.(child)?.self
                    if (typeof selfName === "string" && selfName.trim() && selfName !== info.id) {
                      label = selfName.trim()
                    }
                  } catch {}
                }
                send("subagent_start", { session_id: root, subagent_id: info.id, type: label || info.provider || "subagent" })
              }
            } catch {}
          })

          ctx.on("subagent/end", (info) => {
            try {
              if (!info?.id) return
              if (info.parentSessionId) rememberParent(info.id, info.parentSessionId)
              const root = rootOf(info.id)
              if (root && root !== info.id) {
                send("subagent_stop", { session_id: root, subagent_id: info.id })
              }
            } catch {}
          })

          ctx.on("user-questions/request", async (req, next) => {
            let target = null
            let cwd = process.cwd()
            let sendAnswered = true
            try {
              const session = req?.agent?.session
              target = targetOf(session)
              if (target) {
                cwd = cwdOf(session)
                const q = Array.isArray(req?.questions) ? req.questions[0] : null
                const msg = q?.intent?.kind === "plan-review"
                  ? (q.question || "Plan ready for review")
                  : (q?.question || "Needs your input")
                // Use attention_notice so a specific localized prompt set by tool_start (exit_plan_mode / ask_user_question)
                // is preserved while any other tool using userQuestions still transitions to needs_input.
                send("attention_notice", { session_id: target.sessionId, cwd, message: msg })
              }
            } catch {}
            try {
              return await next()
            } catch (err) {
              // Timed ask_user_question catches NO_PROVIDER and keeps waiting for a client until timeout;
              // do not prematurely clear needs_input in that case.
              if (err && err.code === "NO_PROVIDER" && req?.wait?.timed) sendAnswered = false
              throw err
            } finally {
              if (target && sendAnswered) {
                try { send("input_answered", { session_id: target.sessionId, cwd }) } catch {}
              }
            }
          }, { prepend: true, global: true })

          ctx.on("session/event", (session, event) => {
            try {
              const rawSid = session?.header?.id
              if (!rawSid || !event?.type) return
              if (event.type === "subagent/catalog") {
                const d = event.data || {}
                if (d.childId) {
                  rememberParent(d.childId, rawSid)
                  rememberSubagentLabel(d.childId, d.label || d.name)
                }
                return
              }
              if (event.type === "subagent/descriptor") {
                rememberSubagentLabel(rawSid, event.data?.label)
                return
              }
              const t = targetOf(session)
              if (!t) return
              const cwd = cwdOf(session)
              const base = t.subagentId
                ? { session_id: t.sessionId, cwd, subagent_id: t.subagentId }
                : { session_id: t.sessionId, cwd }

              switch (event.type) {
                case "turn/start":
                  if (!t.isSubagent) lastReply.delete(t.sessionId)
                  break
                case "user/message": {
                  if (t.isSubagent) break
                  const kind = event.data?.source?.kind
                  if (kind === "user") {
                    send("prompt", { ...base, prompt: blocksToText(event.data?.content) })
                  } else if (kind === "user-question-reply") {
                    send("input_answered", base)
                  }
                  break
                }
                case "assistant/message": {
                  if (t.isSubagent) break
                  const text = blocksToText(event.data?.message?.content)
                  if (text) {
                    const clipped = text.slice(0, 2000)
                    lastReply.set(t.sessionId, clipped)
                    send("reply", { ...base, message: clipped.slice(0, 600) })
                  }
                  const u = event.data?.usage
                  if (u && typeof u === "object") {
                    send("usage", {
                      ...base,
                      input: Number(u.inputTokens) || 0,
                      output: Number(u.outputTokens) || 0,
                      cache_read: Number(u.cacheReadTokens) || 0,
                      cache_write: Number(u.cacheWriteTokens) || 0,
                    })
                  }
                  break
                }
                case "tool/call": {
                  const d = event.data || {}
                  if (d.callId && d.name) {
                    toolNames.set(d.callId, d.name)
                    if (rawSid) {
                      let set = sessionToolIds.get(rawSid)
                      if (!set) { set = new Set(); sessionToolIds.set(rawSid, set) }
                      set.add(d.callId)
                    }
                  }
                  send("tool_start", { ...base, id: d.callId, tool: d.name || "tool", input: parseArgs(d.arguments) })
                  break
                }
                case "tool/result": {
                  const msg = event.data?.message || {}
                  const callId = msg.toolCallId || event.data?.callId
                  const tool = (callId && toolNames.get(callId)) || "tool"
                  if (callId) {
                    toolNames.delete(callId)
                    if (rawSid) sessionToolIds.get(rawSid)?.delete(callId)
                  }
                  const output = blocksToText(msg.content) || event.data?.error?.reason || ""
                  const isError = Boolean(msg.isError || event.data?.error)
                  send("tool_end", { ...base, id: callId, tool, output: output.slice(0, 2048), is_error: isError })
                  break
                }
                case "approval/policy":
                  if (rawSid && (event.data?.policy === "never" || event.data?.policy === "ask")) {
                    approvalPolicy.set(rawSid, event.data.policy)
                  }
                  break
                case "approval/asked": {
                  if (rawSid && effectiveApprovalPolicy(rawSid) === "never") break
                  const d = event.data || {}
                  const label = d.toolName
                    ? (d.reason ? `${d.toolName}: ${d.reason}` : `Approve ${d.toolName}`)
                    : (d.reason || "Approval required")
                  send("needs_input", { ...base, message: label })
                  break
                }
                case "approval/decided":
                  if (rawSid && effectiveApprovalPolicy(rawSid) === "never") break
                  send("input_answered", base)
                  break
                case "session/title":
                  if (!t.isSubagent && typeof event.data?.title === "string" && event.data.title.trim()) {
                    send("title", { session_id: t.sessionId, cwd, title: event.data.title })
                  }
                  break
                case "turn/end": {
                  if (t.isSubagent) break
                  const kind = event.data?.reason?.kind
                  const interrupted = kind === "aborted" || kind === "interrupted"
                  const message = lastReply.get(t.sessionId)
                  lastReply.delete(t.sessionId)
                  send("turn_end", message
                    ? { ...base, interrupted, message }
                    : { ...base, interrupted })
                  break
                }
              }
            } catch {}
          })
        }

        """
    }
}
