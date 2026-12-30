import Foundation
import CryptoKit

// MARK: - OpenClaw workspace

/// Adapts the app's allowlisted operations to the authenticated Gateway.
/// Unknown operations return nil. Never forward an arbitrary method or query.
@MainActor
final class OpenClawWorkspace {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]
    typealias Call = @MainActor (String, Object) async throws -> JSON

    let call: Call
    var sharedAvailable = false
    var canRenameAgents = false
    var canRemoveAgents = false
    // The adapter's request scope still requires schedulesEdit/schedulesRun;
    // these advertised capabilities also drive each task's UI action state.
    var canEditNativeSchedules = true
    var canRunNativeSchedules = true
    var canonicalSessions: [String: String] = [:]
    var runBindings: [String: ScheduledRun] = [:]
    var recentRunIDs: [String] = []
    let scope: String?
    var personalityLibrary: [String: Object] = [:]
    var personalityReads: [String: (Bootstrap, Object)] = [:]
    private var directory: [Agent] = []
    private var prefs: [String: Object] = [:]
    private var savingDisplay = Set<String>()
    private var ephemeralAvatars: [String: JSON] = [:]
    /// The project notes this device has for a bot (`OpenClawProjectState`).
    var forgetProjects: ((String) -> Void)?

    init(scope: String? = nil, call: @escaping Call) {
        self.scope = scope
        self.call = call
    }

    struct Agent {
        let id: String
        let profile: String
        let row: Object
        let mainSessionKey: String?

        /// The Gateway also classifies shared, channel and background rows. Never infer a
        /// bot's conversation from a label, a key suffix, or the default agent alone.
        func ownsMain(_ session: Object) -> Bool {
            guard let mainSessionKey else { return false }
            return session["agentId"] == .string(id) && session["key"] == .string(mainSessionKey)
                && session["isMain"] == .boolean(true) && session["kind"] == .string("direct")
                && session["sessionId"]?.string?.isEmpty == false
                && (session["classification"] == nil || session["classification"] == .string("main"))
                && session["isBackground"] != .boolean(true) && session["isDock"] != .boolean(true)
        }

        /// The literal "main" can be an alias even when a different suffix is configured.
        /// It must never slip through as a separate, editable operator-created chat.
        func listsChat(_ session: Object) -> Bool {
            let prefix = "agent:\(id):"
            guard let key = session["key"]?.string, key.hasPrefix(prefix),
                  session["agentId"] == .string(id), session["kind"] == .string("direct"),
                  session["isBackground"] != .boolean(true), session["isDock"] != .boolean(true),
                  !key.hasPrefix(prefix + "bighelp-side:"), !key.hasPrefix(prefix + "bighelp-room:") else { return false }
            if key == mainSessionKey || key == prefix + "main" || session["isMain"] == .boolean(true) {
                return ownsMain(session)
            }
            return key.hasPrefix(prefix + "bighelp:") || session["createdVia"] == .string("operator")
        }

        var model: (provider: String, id: String) {
            OpenClawWorkspace.splitModel(row["model"]?.object?["primary"]?.string ?? row["model"]?.string)
        }
    }

    nonisolated static func splitModel(_ value: String?) -> (provider: String, id: String) {
        guard let value, let slash = value.firstIndex(of: "/") else { return ("", value ?? "") }
        return (String(value[..<slash]), String(value[value.index(after: slash)...]))
    }

    static func required(_ field: JSON?) throws -> String {
        guard let value = field?.string, !value.isEmpty else { throw WorkspaceClientError.invalidRequest }
        return value
    }

    static func rows(_ field: JSON?) throws -> [Object] {
        guard let array = field?.array else { throw WorkspaceClientError.invalidResponse }
        return try array.map {
            guard let row = $0.object else { throw WorkspaceClientError.invalidResponse }
            return row
        }
    }

    func roster(refresh: Bool = false) async throws -> [Agent] {
        if !directory.isEmpty && !refresh { return directory }
        let envelope = try await call("agents.list", [:]).object
        let rows = try Self.rows(envelope?["agents"])
        guard let primary = envelope?["defaultId"]?.string, !rows.isEmpty, rows.count <= 128 else {
            throw WorkspaceClientError.invalidResponse
        }
        // agents.list reports the effective routing configuration. A global session is
        // shared across agents and cannot safely stand in for an individual bot's chat.
        let main = envelope?["mainKey"]?.string
        let perAgent = envelope?["scope"] == .string("per-sender")
            && main?.wholeMatch(of: /[a-z0-9._-]{1,128}/) != nil
        var names = Set<String>()
        let result = try rows.map { row -> Agent in
            guard let id = row["id"]?.string, id.utf8.count <= 64,
                  id.range(of: "^[a-zA-Z0-9][a-zA-Z0-9_-]*$", options: .regularExpression) != nil else {
                throw WorkspaceClientError.invalidResponse
            }
            // "default" names the Gateway's selected agent, not necessarily "main".
            // Escape names reserved by the app without conflating two real agents.
            let profile = id == primary ? "default" : (["all", "default"].contains(id) ? "oc." + id : id)
            guard names.insert(profile).inserted else { throw WorkspaceClientError.invalidResponse }
            return Agent(id: id, profile: profile, row: row,
                         mainSessionKey: perAgent ? main.map { "agent:\(id):\($0)" } : nil)
        }
        guard names.contains("default") else { throw WorkspaceClientError.unavailable(.identityContextUnavailable) }
        if !directory.isEmpty, directory.first(where: { $0.profile == "default" })?.id != primary {
            throw WorkspaceClientError.ownerChanged
        }
        for previous in directory where result.first(where: { $0.profile == previous.profile })?.mainSessionKey != previous.mainSessionKey {
            canonicalSessions[previous.profile] = nil
        }
        directory = result
        return result
    }

    /// The app's name for a bot the roster has listed; nil for one it hasn't.
    func listedProfile(_ agentID: String) -> String? { directory.first { $0.id == agentID }?.profile }

    func ownsMain(_ row: Object, profile: String) -> Bool {
        directory.first(where: { $0.profile == profile })?.ownsMain(row) == true
    }

    func agent(_ profile: String) async throws -> Agent {
        let agents = try await roster()
        if let existing = agents.first(where: { $0.profile == profile }) { return existing }
        throw WorkspaceClientError.rejected(code: "profile_unavailable")
    }

    func agentID(_ profile: String) async throws -> String {
        try await agent(profile).id
    }

    func profile(_ agentID: String) async throws -> String {
        guard let agent = try await roster().first(where: { $0.id == agentID }) else {
            throw WorkspaceClientError.rejected(code: "profile_unavailable")
        }
        return agent.profile
    }

    func rpc(_ method: String, _ params: Object) async throws -> JSON? {
        switch method {
        case "profiles.list":
            var profiles: [JSON] = []
            for row in try await roster(refresh: true) { profiles.append(try await summary(row)) }
            return .object(["profiles": .array(profiles)])
        case "profiles.describe":
            let row = try await agent(Self.required(params["name"]))
            return .object(["name": .string(row.profile), "model": .object([
                "provider": .string(row.model.provider), "default": .string(row.model.id)
            ])])
        case "profiles.create": return try await createAgent(params)
        case "profiles.configure": return try await configureAgent(params)
        case "profiles.get_asset", "profiles.set_asset":
            return try await avatar(method, params)
        case "model.options", "config.get", "setup.status", "setup.runtime_check":
            return try await modelRPC(method, params)
        case "plugins.manage" where params["action"]?.string == "list":
            return try await plugins()
        case "mcp.servers.list": return try await mcpServers()
        case "projects.list", "projects.get", "projects.for_cwd", "projects.discover_repos":
            return try await projects(method, params)
        default: return nil
        }
    }

    func http(_ request: DirectHermesHTTPRequest) async throws -> JSON? {
        var query: [String: String] = [:]
        for item in request.query {
            guard query[item.name] == nil, let value = item.value else { throw WorkspaceClientError.invalidRequest }
            query[item.name] = value
        }
        let profile = query["profile"] ?? request.body?["profile"]?.string ?? "default"
        let path = request.path.split(separator: "/").map(String.init)
        if request.path.hasPrefix("/api/cron/") {
            return try await schedules(request, path: path, profile: profile, query: query)
        }
        if path.count >= 2 && path[0] == "api" && path[1] == "profiles" {
            return try await profilesHTTP(request, path: path)
        }
        switch (request.method, request.path) {
        case (.get, "/api/status"):
            let health = try await call("health", [:]).object
            guard let ok = health?["ok"]?.boolean else { throw WorkspaceClientError.invalidResponse }
            let version = try await call("status", [:]).object?["runtimeVersion"]?.string
            return .object(["version": .string(version ?? "OpenClaw"),
                "overall": .string(ok ? "ok" : "degraded"), "gateway_running": .boolean(true),
                "gateway_mode": .string("OpenClaw")])
        case (.get, "/api/system/stats"): return try await systemStats()
        case (.get, "/api/memory"): return try await memory(profile)
        case (.get, "/api/logs"): return try await logs(query)
        case (.get, "/api/config"), (.get, "/api/model/options"), (.get, "/api/model/info"),
             (.get, "/api/model/recommended-default"), (.post, "/api/model/set"):
            return try await modelHTTP(request, profile: profile, query: query)
        case (.get, "/api/analytics/usage"), (.get, "/api/analytics/models"):
            return try await usage(profile, days: Int(query["days"] ?? "30"))
        case (.get, "/api/dashboard/plugins/hub"): return try await plugins()
        case (.get, "/api/mcp/servers"): return try await mcpServers()
        case (.get, "/api/skills"), (.get, "/api/skills/content"),
             (.get, "/api/skills/hub/sources"), (.get, "/api/skills/hub/official"),
             (.get, "/api/skills/hub/search"), (.get, "/api/skills/hub/preview"):
            return try await skills(profile, route: request.path, query: query)
        case (.get, "/api/tools/toolsets"): return try await toolsets(profile)
        case (.get, "/api/messaging/platforms"): return try await channels()
        case (.get, "/api/files"), (.get, "/api/files/read"), (.get, "/api/fs/list"), (.get, "/api/fs/read-text"):
            return try await files(request.path, profile: profile, path: query["path"])
        default: return nil
        }
    }

    // Display metadata has no stock Gateway namespace. Keep it on this device,
    // scoped to the verified connection and the real agent identifier.
    private func storageKey(_ id: String) -> String? {
        guard let scope, !scope.isEmpty else { return nil }
        return "bighelp.openclaw.display." + Data(scope.utf8).base64EncodedString() + "." + id
    }

    private func preferences(_ id: String) -> Object {
        guard let key = storageKey(id) else { return prefs[id] ?? [:] }
        guard let data = UserDefaults.standard.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode(Object.self, from: data)) ?? [:]
    }

    private func save(_ data: Object, for id: String) throws {
        if let key = storageKey(id) {
            UserDefaults.standard.set(try JSONEncoder().encode(data), forKey: key)
        } else {
            prefs[id] = data
        }
    }

    private func summary(_ agent: Agent, skillCount: Int? = nil) async throws -> JSON {
        let shared = try await sharedRead(agent.id, "display")
        let settings = shared?.value ?? preferences(agent.id)
        let alias = settings["metadata"]?.object?["title"]?.string
        let displayName = [alias, agent.row["name"]?.string, agent.row["identity"]?.object?["name"]?.string]
            .compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? agent.id
        var row: Object = [
            "name": .string(agent.profile), "is_default": .boolean(agent.profile == "default"),
            "display_name": .string(displayName),
            "description": settings["description"] ?? agent.row["description"] ?? .string(""),
            "ui_meta": .object(["hermes-bots": settings["metadata"] ?? .object([:])]),
            "ui_meta_revisions": .object(["hermes-bots": settings["revision"] ?? .integer(0)]),
            "has_avatar": .boolean(shared?.hasAvatar ?? avatarFile(agent.id).map { FileManager.default.fileExists(atPath: $0.path) }
                ?? (ephemeralAvatars[agent.id] != nil)),
        ]
        if let key = canonicalSessions[agent.profile] {
            row["canonical_session"] = .object(["id": .string(key), "profile": .string(agent.profile), "title": .string("Main Chat"),
                                                 "openclaw_main": .boolean(true)])
        }
        if let skillCount {
            row["skill_count"] = .integer(skillCount)
            row["has_env"] = .boolean(false)
            row["has_alias"] = .boolean(false)
            row["description_auto"] = .boolean(false)
            row["gateway_running"] = .boolean(true)
            row["path"] = agent.row["workspace"]
            if !agent.model.id.isEmpty { row["model"] = .string(agent.model.id) }
            if !agent.model.provider.isEmpty { row["provider"] = .string(agent.model.provider) }
        }
        return .object(row)
    }

    private func avatarFile(_ id: String) -> URL? {
        guard let scope, scope.utf8.count == 64, scope.allSatisfy(\.isHexDigit),
              let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        return base.appendingPathComponent("BighelpOpenClaw", isDirectory: true)
            .appendingPathComponent(scope, isDirectory: true)
            .appendingPathComponent(id + ".json")
    }

    private func avatar(_ method: String, _ params: Object) async throws -> JSON {
        guard params["asset"] == .string("avatar") else { throw WorkspaceClientError.invalidRequest }
        let id = try await agentID(Self.required(params["name"]))
        let file = avatarFile(id)
        let shared = try await sharedRead(id, "avatar")
        if method == "profiles.get_asset" {
            if let value = shared?.value { return .object(value) }
            if let file, FileManager.default.fileExists(atPath: file.path) {
                return try JSONDecoder().decode(JSON.self, from: Data(contentsOf: file))
            }
            return ephemeralAvatars[id] ?? .object(["found": .boolean(false)])
        }
        var size = 0
        if params["clear"] == .boolean(true) {
            if let shared { try await sharedSave(shared, ["found": .boolean(false)]) }
            if let file, FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
            ephemeralAvatars[id] = nil
        } else {
            let value = try Self.required(params["data"])
            guard value.utf8.count <= 2_800_000, let separator = value.firstIndex(of: ","),
                  let mime = ["image/jpeg", "image/png", "image/webp"].first(where: { value.hasPrefix("data:\($0);base64,") }),
                  let bytes = Data(base64Encoded: String(value[value.index(after: separator)...])),
                  (1...2_000_000).contains(bytes.count) else { throw WorkspaceClientError.invalidRequest }
            size = bytes.count
            let avatar: JSON = .object(["found": .boolean(true), "data": .string(value),
                "size": .integer(size), "mime": .string(mime)])
            if let shared { try await sharedSave(shared, avatar.object ?? [:]) }
            else if let file {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(avatar).write(to: file, options: .atomic)
            } else {
                ephemeralAvatars[id] = avatar
            }
        }
        return .object(["ok": .boolean(true), "asset": .string("avatar"), "size": .integer(size)])
    }

    private func configureAgent(_ params: Object) async throws -> JSON {
        let row = try await agent(Self.required(params["name"]))
        var applied: Object = [:]
        if params["provider"] != nil || params["model"] != nil {
            let result = try await chooseModel(row, params: params)
            if result.object?["confirm_required"] == .boolean(true) { return result }
            applied["model"] = .boolean(true)
        }
        if let content = params["soul"]?.string {
            try await writeSoul(row.id, content: content)
            applied["soul"] = .boolean(true)
        }
        guard params["description"] != nil || params["ui_meta"] != nil else {
            return .object(["ok": .boolean(true), "name": .string(row.profile), "applied": .object(applied)])
        }
        guard savingDisplay.insert(row.id).inserted else { throw WorkspaceClientError.conflict }
        defer { savingDisplay.remove(row.id) }
        let shared = try await sharedRead(row.id, "display")
        var settings = shared?.value ?? preferences(row.id)
        if let description = params["description"]?.string {
            guard description.utf8.count <= 4096 else { throw WorkspaceClientError.invalidRequest }
            settings["description"] = .string(description)
            applied["description"] = .boolean(true)
        }
        if let meta = params["ui_meta"]?.object?["hermes-bots"] {
            let revision = settings["revision"]?.integer ?? 0
            guard params["ui_meta_expected_revisions"]?.object?["hermes-bots"]?.integer == revision, (0..<Int.max).contains(revision) else {
                return .object(["applied": .object(["ui_meta": .boolean(false),
                    "ui_meta_conflicts": .array([.string("hermes-bots")])])])
            }
            guard var namespace = meta.object, try JSONEncoder().encode(meta).count <= 65536 else {
                throw WorkspaceClientError.invalidRequest
            }
            // Only a configured agent has a name in agents.list. OpenClaw rejects
            // agents.update for the implicit default. Keep its scoped display alias,
            // as we also do for operators without permission to rename agents.
            if canRenameAgents, let previous = row.row["name"]?.string, !previous.isEmpty,
               let title = namespace["title"]?.string, title != settings["metadata"]?.object?["title"]?.string {
                guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, title.utf8.count <= 800,
                      title.rangeOfCharacter(from: .newlines) == nil else { throw WorkspaceClientError.invalidRequest }
                if title != previous {
                    let result = try await call("agents.update", ["agentId": .string(row.id), "name": .string(title)])
                    guard result.object?["ok"] == .boolean(true), result.object?["agentId"] == .string(row.id),
                          let updated = try await roster(refresh: true).first(where: { $0.id == row.id }),
                          updated.row["name"] == .string(title) else { throw WorkspaceClientError.outcomeUnknown }
                }
                // A local copy would hide subsequent renames made on the Gateway.
                namespace.removeValue(forKey: "title")
            }
            settings["metadata"] = .object(namespace)
            settings["revision"] = .integer(revision + 1)
            applied["ui_meta"] = .boolean(true)
        }
        if applied["ui_meta"] != nil || applied["description"] != nil {
            if let shared { try await sharedSave(shared, settings) }
            else { try save(settings, for: row.id) }
        }
        return .object(["ok": .boolean(true), "name": .string(row.profile), "applied": .object(applied)])
    }

    private func createAgent(_ params: Object) async throws -> JSON {
        let name = try Self.required(params["name"])
        guard name.range(of: "^[a-z0-9][a-z0-9-]{0,63}$", options: .regularExpression) != nil,
              !["all", "default"].contains(name),
              params["no_skills"] != .boolean(true), params["clone_all"] != .boolean(true) else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        guard try await !roster(refresh: true).contains(where: { $0.id == name }) else {
            throw WorkspaceClientError.conflict
        }
        let source: [Bootstrap]
        if let profile = params["clone_from"]?.string {
            source = try await cloneSource(profile)
        } else { source = [] }
        let auth = params["mirror_credentials"] == .boolean(true)
        let skills = params["copy_skills"] == .boolean(true)
        let history = params["copy_history"] == .boolean(true)
        let policy = params["copy_policy"] == .boolean(true)
        let created: JSON
        if auth || skills || history {
            guard let from = source.first?.agent else { throw WorkspaceClientError.invalidRequest }
            created = try await call("bighelp.clone", ["source": .string(from), "destination": .string(name),
                "credentials": .boolean(auth), "skills": .boolean(skills), "history": .boolean(history)])
            guard created.object?["credentials"] == .boolean(auth), created.object?["skills"] == .boolean(skills),
                  created.object?["history"] == .boolean(history) else { throw WorkspaceClientError.outcomeUnknown }
        } else {
            created = try await call("agents.create", ["name": .string(name), "agentId": .string(name),
                                                        "onboarding": .boolean(false)])
        }
        guard created.object?["ok"] == .boolean(true), created.object?["agentId"]?.string == name else {
            throw WorkspaceClientError.outcomeUnknown
        }
        guard try await roster(refresh: true).contains(where: { $0.id == name }) else {
            throw WorkspaceClientError.outcomeUnknown
        }
        try await forgetChoices(of: name)
        if !source.isEmpty {
            guard let directory = created.object?["workspace"]?.string else { throw WorkspaceClientError.outcomeUnknown }
            do { try await applyClone(source, destination: name, directory: directory) }
            catch { throw WorkspaceClientError.outcomeUnknown }
        }
        let settings = ["description": params["description"] ?? .string("")]
        if let shared = try await sharedRead(name, "display") { try await sharedSave(shared, settings) }
        else { try save(settings, for: name) }
        if policy, let from = source.first?.agent { try await copyPolicy(from: from, to: name) }
        return .object(["ok": .boolean(true), "name": .string(name), "mirrored": .object([
            "auth": .boolean(auth), "skills": .boolean(skills), "history": .boolean(history), "policy": .boolean(policy),
            "env": .boolean(false), "voice": .boolean(false), "model_inherited": .boolean(policy)
        ])])
    }

    static let deletionUnavailable = "Manage this Gateway is required to remove a bot while keeping its files."

    private func deletionRefusal(_ reason: String) -> DirectHermesError {
        .rpcRejected(code: 4030, message: HermesRefusalMessage(reason, openClaw: true))
    }

    /// The stock deletion RPC is not safe even with deleteFiles:false: an
    /// interrupted deletion can resume with its original, destructive policy.
    /// Remove only the reviewed config entry instead. Nothing in this path
    /// moves a folder, deletes its stores, or invokes agents.delete.
    private func reviewRemoval(_ profile: String) async throws -> (agent: Agent, revision: String, token: String, roster: [Agent]) {
        guard canRemoveAgents else { throw deletionRefusal(Self.deletionUnavailable) }
        let agents = try await roster(refresh: true)
        guard let target = agents.first(where: { $0.profile == profile }), target.profile != "default",
              target.id != "main", !["__proto__", "constructor", "prototype"].contains(target.id) else {
            throw deletionRefusal("The computer's main or default bot cannot be removed.")
        }
        let config = try await call("config.get", [:]).object
        guard config?["valid"] == .boolean(true), config?["applyFailed"] != .boolean(true),
              let revision = config?["hash"]?.string, !revision.isEmpty, revision.utf8.count <= 512,
              let saved = config?["configRevisionHash"]?.string, !saved.isEmpty,
              config?["appliedConfigHash"] == .string(saved),
              var source = config?["sourceConfig"]?.object,
              var settings = source["agents"]?.object, var entries = settings["entries"]?.object,
              let entry = entries.removeValue(forKey: target.id)?.object else {
            throw deletionRefusal("The Gateway could not verify this bot's current configuration. Refresh and try again.")
        }
        guard entry["default"] != .boolean(true), entry["kind"] != .string("system") else {
            throw deletionRefusal("The computer's default or system bot cannot be removed.")
        }
        settings["entries"] = .object(entries)
        source["agents"] = .object(settings)
        // A configured reference may otherwise be silently routed to the
        // default agent. Do not modify another bot, binding, or included file.
        func references(_ value: JSON) -> Bool {
            switch value {
            case .string(let text):
                return text == target.id || text.hasPrefix("agent:" + target.id + ":")
            case .array(let values):
                return values.contains(where: references)
            case .object(let values):
                return values.keys.contains { $0 == "$include" || $0 == target.id ||
                    $0.hasPrefix("agent:" + target.id + ":") } || values.values.contains(where: references)
            default: return false
            }
        }
        guard !references(.object(source)) else {
            throw deletionRefusal("This bot is still referenced in Gateway settings. Remove its bindings or dependencies before deleting it.")
        }
        // Although config-only removal never touches data, avoid retiring
        // ambiguous shared workspace identities.
        guard let path = target.row["workspace"]?.string, path.hasPrefix("/") else {
            throw deletionRefusal("The Gateway could not verify this bot's workspace.")
        }
        let root = URL(fileURLWithPath: path).standardizedFileURL.path
        for other in agents where other.id != target.id {
            guard let path = other.row["workspace"]?.string, path.hasPrefix("/") else {
                throw deletionRefusal("The Gateway could not verify the other bots' workspaces.")
            }
            let directory = URL(fileURLWithPath: path).standardizedFileURL.path
            // Native agents.create normally allocates a distinct child directory
            // of the default workspace. Config-only removal leaves both intact.
            guard directory != root else {
                throw deletionRefusal("This bot shares a workspace with another bot. Separate their workspaces before deleting it.")
            }
        }
        // Look at Gateway work, not just the chats this device knows about.
        // Refuse scheduled jobs (including paused ones) so their next run
        // cannot be silently reassigned. Refuse any active session.
        let jobs = try await call("cron.list", ["agentId": .string(target.id), "includeDisabled": .boolean(true),
                                               "offset": .integer(0), "limit": .integer(200)]).object
        guard jobs?["hasMore"] == .boolean(false), jobs?["jobs"]?.array == [] else {
            throw deletionRefusal("Remove this bot's scheduled tasks before deleting it.")
        }
        let sessions = try await call("sessions.list", ["agentId": .string(target.id), "activeOnly": .boolean(true),
            "archived": .string("all"), "limit": .integer(200), "offset": .integer(0)]).object
        guard sessions?["hasMore"] == .boolean(false), sessions?["sessions"]?.array == [] else {
            throw deletionRefusal("This bot is still working. Stop its chats and background work before deleting it.")
        }
        // Also bind to the agent's creation metadata, so deleting or recreating
        // a bot with the same display name cannot reuse an old review.
        let tokenData: JSON = .array([.string(revision), .string(saved), .string(target.id),
            .string(root), target.row["createdAt"] ?? .null])
        let token = Data(SHA256.hash(data: try JSONEncoder().encode(tokenData))).base64EncodedString()
        return (target, revision, token, agents)
    }

    private func removeAgent(_ profile: String, expected: String) async throws -> JSON {
        let reviewed = try await reviewRemoval(profile)
        guard reviewed.token == expected else {
            throw deletionRefusal("This bot changed while you were reviewing it. Refresh before trying again.")
        }
        let patch: JSON = .object(["agents": .object(["entries": .object([reviewed.agent.id: .null])])])
        let raw = String(decoding: try JSONEncoder().encode(patch), as: UTF8.self)
        let receipt = try await call("config.patch", ["baseHash": .string(reviewed.revision), "raw": .string(raw),
                                                       "response": .string("summary")]).object
        guard receipt?["ok"] == .boolean(true),
              receipt?["changedPaths"]?.array == [.string("agents.entries." + reviewed.agent.id)] else {
            throw WorkspaceClientError.outcomeUnknown
        }
        // A config.patch may hot-reload asynchronously. Confirm its effect
        // with reads only; never replay the mutation on a timeout/reconnect.
        let expectedIDs = Set(reviewed.roster.map(\.id)).subtracting([reviewed.agent.id])
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            let current = try await call("config.get", [:]).object
            guard current?["valid"] == .boolean(true), current?["applyFailed"] != .boolean(true),
                  let revision = current?["configRevisionHash"]?.string, !revision.isEmpty,
                  let entries = current?["sourceConfig"]?.object?["agents"]?.object?["entries"]?.object,
                  entries[reviewed.agent.id] == nil else { throw WorkspaceClientError.outcomeUnknown }
            if current?["appliedConfigHash"] == .string(revision),
               Set(try await roster(refresh: true).map(\.id)) == expectedIDs {
                forgetDeviceChoices(of: reviewed.agent.id)
                canonicalSessions[profile] = nil
                return .object(["ok": .boolean(true)])
            }
            guard ContinuousClock.now < deadline else { break }
            try await Task.sleep(for: .milliseconds(250))
        } while true
        throw WorkspaceClientError.outcomeUnknown
    }

    /// A new bot has nothing that was saved for an earlier one of its name, on this device or, with the plugin,
    /// on the Gateway. The plugin reads and saves only for a bot that is there, so this waits for the new one.
    private func forgetChoices(of id: String) async throws {
        forgetDeviceChoices(of: id)
        for item in ["voice", "personalities", "projects", "avatar"] {
            guard let saved = try await sharedRead(id, item), saved.revision > 0 else { continue }
            try await sharedSave(saved, item == "avatar" ? ["found": .boolean(false)] : [:])
        }
    }

    private func forgetDeviceChoices(of id: String) {
        ephemeralAvatars[id] = nil
        if let file = avatarFile(id) { try? FileManager.default.removeItem(at: file) }
        forgetSpeech(of: id)
        forgetPersonalities(of: id)
        forgetProjects?(id)
    }

    private func soul(_ id: String) async throws -> Object {
        let result = try await call("agents.files.get", ["agentId": .string(id), "name": .string("SOUL.md")])
        guard let row = result.object, row["agentId"] == .string(id),
              let file = row["file"]?.object, file["name"] == .string("SOUL.md"),
              file["missing"] == .boolean(true) || file["content"]?.string != nil else {
            throw WorkspaceClientError.invalidResponse
        }
        return row
    }

    /// The hash read here only covers the write itself. `original`, the text the editor opened with, also
    /// refuses an edit older than what's in the file now.
    private func writeSoul(_ id: String, content: String, replacing original: String? = nil) async throws {
        let previous = try await soul(id)
        guard let file = previous["file"]?.object, let workspace = previous["workspace"]?.string,
              content.utf8.count <= 524288 else { throw WorkspaceClientError.invalidResponse }
        if let original, !original.utf8.elementsEqual((file["content"]?.string ?? "").utf8) {
            throw WorkspaceClientError.conflict
        }
        var params: Object = ["agentId": .string(id), "name": .string("SOUL.md"),
            "content": .string(content), "expectedWorkspace": .string(workspace)]
        if file["missing"] == .boolean(true) { params["expectedMissing"] = .boolean(true) }
        else if let hash = file["hash"]?.string { params["expectedHash"] = .string(hash) }
        else { throw WorkspaceClientError.unavailable(.unsupportedHost) }
        let result: Object?
        do { result = try await call("agents.files.set", params).object }
        catch DirectHermesError.rpcRejected(code: 4091, _) { throw WorkspaceClientError.conflict }
        guard result?["ok"] == .boolean(true), result?["agentId"] == .string(id),
              result?["file"]?.object?["name"] == .string("SOUL.md") else { throw WorkspaceClientError.outcomeUnknown }
    }

    private func profilesHTTP(_ request: DirectHermesHTTPRequest, path: [String]) async throws -> JSON? {
        if request.method == .get && path.count == 2 {
            var profiles: [JSON] = []
            for row in try await roster(refresh: true) {
                let skills = try await call("skills.status", ["agentId": .string(row.id), "projection": .string("names")])
                guard let count = skills.object?["skills"]?.array?.count else { throw WorkspaceClientError.invalidResponse }
                profiles.append(try await summary(row, skillCount: count))
            }
            return .object(["profiles": .array(profiles)])
        }
        if request.method == .get && request.path == "/api/profiles/active" {
            _ = try await agentID("default")
            return .object(["current": .string("default"), "active": .string("default")])
        }
        if path.count == 4, path[3] == "delete-review", request.method == .get,
           let profile = path[2].removingPercentEncoding {
            let reviewed = try await reviewRemoval(profile)
            return .object(["revision": .string(reviewed.token)])
        }
        if request.method == .delete, path.count == 3 {
            guard let profile = path[2].removingPercentEncoding,
                  let expected = request.body?["revision"]?.string else {
                throw deletionRefusal("Review the bot before deleting it.")
            }
            return try await removeAgent(profile, expected: expected)
        }
        guard path.count == 4, path[3] == "soul",
              let profile = path[2].removingPercentEncoding else { return nil }
        let id = try await agentID(profile)
        switch request.method {
        case .get:
            do {
                guard let file = try await soul(id)["file"]?.object else { throw WorkspaceClientError.invalidResponse }
                return .object(["content": file["content"] ?? .string(""), "exists": .boolean(file["missing"] == .boolean(false))])
            } catch DirectHermesError.rpcRejected(let code, _) where code == 4030 || code == -32601 {
                throw WorkspaceClientError.unavailable(.unsupportedOperation)
            }
        case .put:
            guard let content = request.body?["content"]?.string else { throw WorkspaceClientError.invalidRequest }
            try await writeSoul(id, content: content, replacing: request.body?["expected_content"]?.string)
            return .object(["ok": .boolean(true)])
        default: return nil
        }
    }
}
