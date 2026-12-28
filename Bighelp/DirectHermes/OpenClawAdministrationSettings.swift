import Foundation

extension OpenClawAdministration {
    struct Settings: Equatable {
        let hash: String
        let agent: String
        let allowedSkills: [String]?
        let inheritedSkills: [String]?
        let acceptsArchives: Bool
        let timeZone: String?
        let timeout: Int?
        let concurrency: Int?
        let runtime: Runtime
        var thinking: String? { runtime.thinking }
        let childModelHasOptions: Bool
        let steeringEnabled: Bool
        let hooksEnabled: Bool
        let hasToken: Bool
        let managedRoutes: [String]
    }

    /// Select an agent in the current roster before opening a config editor.
    /// Keep the public revision and editable values only, never the full config.
    func settings() async throws -> Settings {
        try await readConfig(agent: agentID()).state
    }

    private func readConfig(agent: String) async throws -> (state: Settings, mappings: [JSON]) {
        let response = try await request("config.get", [:])
        guard response["valid"] == .boolean(true), let hash = response["hash"]?.string,
              !hash.isEmpty, hash.utf8.count <= 200, let effective = response["config"]?.object,
              let source = response["sourceConfig"]?.object else { throw WorkspaceClientError.invalidResponse }
        if response["applyFailed"] == .boolean(true) ||
            (response["appliedConfigHash"] != nil && response["configRevisionHash"] != response["appliedConfigHash"]) {
            throw WorkspaceClientError.conflict
        }
        let agents = source["agents"]?.object
        let defaults = agents?["defaults"]?.object
        let entry = agents?["entries"]?.object?[agent]?.object
        let hooks = source["hooks"]?.object ?? [:]
        let mappings = hooks["mappings"]?.array ?? []
        guard mappings.count <= 997, hooks["mappings"] == nil || hooks["mappings"]?.array != nil else {
            throw WorkspaceClientError.invalidResponse
        }
        let managed: [String] = mappings.compactMap {
            guard let name = $0.object?["match"]?.object?["path"]?.string,
                  Self.routeNameValid(name), $0 == Self.route(name, agent: agent) else { return nil }
            return name
        }
        func allowlist(_ value: JSON?) throws -> [String]? {
            guard let value else { return nil }
            guard let ids = value.array, ids.count <= 2048 else { throw WorkspaceClientError.invalidResponse }
            return try ids.map {
                guard let name = $0.string, !name.isEmpty, name.utf8.count <= 256 else { throw WorkspaceClientError.invalidResponse }
                return name
            }
        }
        return (try Settings(hash: hash, agent: agent, allowedSkills: allowlist(entry?["skills"]),
            inheritedSkills: allowlist(defaults?["skills"]),
            acceptsArchives: effective["skills"]?.object?["install"]?.object?["allowUploadedArchives"] == .boolean(true),
            timeZone: defaults?["userTimezone"]?.string, timeout: defaults?["timeoutSeconds"]?.integer,
            concurrency: defaults?["maxConcurrent"]?.integer, runtime: Runtime(entry: entry, defaults: defaults),
            childModelHasOptions: entry?["subagents"]?.object?["model"]?.object != nil,
            steeringEnabled: effective["gateway"]?.object?["sessionControl"]?.object?["steeringEnabled"] == .boolean(true),
            hooksEnabled: hooks["enabled"] == .boolean(true), hasToken: hooks["token"]?.string?.isEmpty == false,
            managedRoutes: Array(Set(managed)).sorted()), mappings)
    }

    func patch(_ payload: Object, settings: Settings, replacing: [String] = []) async throws -> Settings {
        guard try await agentID() == settings.agent else { throw WorkspaceClientError.ownerChanged }
        guard try await readConfig(agent: settings.agent).state.hash == settings.hash else { throw WorkspaceClientError.conflict }
        let raw = try JSONEncoder().encode(payload)
        guard raw.count <= 512 * 1024 else { throw WorkspaceClientError.capacityExceeded }
        var fields: Object = ["baseHash": .string(settings.hash), "response": .string("summary"),
                              "raw": .string(String(decoding: raw, as: UTF8.self))]
        if !replacing.isEmpty { fields["replacePaths"] = .array(replacing.map(JSON.string)) }
        let result = try await request("config.patch", fields, mutation: true)
        guard result["ok"] == .boolean(true), result["restartPending"] != .boolean(true),
              let after = try? await readConfig(agent: settings.agent).state, result["hash"] == .string(after.hash)
        else { throw WorkspaceClientError.outcomeUnknown }
        return after
    }

    static let thinkingLevels = ["off", "minimal", "low", "medium", "high", "xhigh", "adaptive", "max", "ultra", "persistent"]

    func configure(settings: Settings, timeZone: String?, timeout: Int?, concurrency: Int?, thinking: String?,
                   steeringEnabled: Bool? = nil) async throws {
        try begin(.configEdit)
        defer { end() }
        var defaults: Object = [:]
        if timeZone != settings.timeZone {
            if let timeZone, TimeZone(identifier: timeZone) == nil { throw WorkspaceClientError.invalidRequest }
            defaults["userTimezone"] = timeZone.map(JSON.string) ?? .null
        }
        if timeout != settings.timeout {
            if let timeout, !(1...604_800).contains(timeout) { throw WorkspaceClientError.invalidRequest }
            defaults["timeoutSeconds"] = timeout.map(JSON.integer) ?? .null
        }
        if concurrency != settings.concurrency {
            if let concurrency, !(1...128).contains(concurrency) { throw WorkspaceClientError.invalidRequest }
            defaults["maxConcurrent"] = concurrency.map(JSON.integer) ?? .null
        }
        var agents: Object = [:]
        if !defaults.isEmpty { agents["defaults"] = .object(defaults) }
        if thinking != settings.thinking {
            if let thinking, !Self.thinkingLevels.contains(thinking) { throw WorkspaceClientError.invalidRequest }
            agents["entries"] = .object([settings.agent: .object(["thinkingDefault": thinking.map(JSON.string) ?? .null])])
        }
        var changes: Object = [:]
        if !agents.isEmpty { changes["agents"] = .object(agents) }
        if let steeringEnabled, steeringEnabled != settings.steeringEnabled {
            changes["gateway"] = .object(["sessionControl": .object(["steeringEnabled": .boolean(steeringEnabled)])])
        }
        guard !changes.isEmpty else { throw WorkspaceClientError.invalidRequest }
        let after = try await patch(changes, settings: settings)
        guard after.steeringEnabled == (steeringEnabled ?? settings.steeringEnabled), after.timeZone == timeZone, after.timeout == timeout, after.concurrency == concurrency,
              after.thinking == thinking else { throw WorkspaceClientError.outcomeUnknown }
    }

    func setHooks(enabled: Bool, newToken: String?, settings: Settings) async throws {
        try begin(.webhooksEdit)
        defer { end() }
        var hooks: Object = ["enabled": .boolean(enabled)]
        if let token = newToken {
            guard Self.validSecret(token), token.utf8.count >= 24 else { throw WorkspaceClientError.invalidRequest }
            hooks["token"] = .string(token)
        }
        guard !enabled || newToken != nil || settings.hasToken else { throw WorkspaceClientError.invalidRequest }
        let after = try await patch(["hooks": .object(hooks)], settings: settings)
        guard after.hooksEnabled == enabled, (!enabled && newToken == nil) || after.hasToken else {
            throw WorkspaceClientError.outcomeUnknown
        }
    }

    private static func routeNameValid(_ name: String) -> Bool {
        validName(name, max: 64) && name == name.lowercased() && !name.contains(".") &&
            !["agent", "wake", "gmail", "constructor", "prototype"].contains(name)
    }

    private static func route(_ name: String, agent: String) -> JSON {
        .object(["id": .string("bighelp-" + name), "match": .object(["path": .string(name)]),
                 "agentId": .string(agent), "action": .string("agent"), "deliver": .boolean(false),
                 "messageTemplate": .string("{{text}}")])
    }

    /// Remove only exact mappings created by this form. Never replace masked
    /// settings, authored templates or transform definitions with projected data.
    func changeHook(_ name: String, remove: Bool, settings: Settings) async throws {
        try begin(.webhooksEdit)
        defer { end() }
        guard Self.routeNameValid(name) else { throw WorkspaceClientError.invalidRequest }
        let snapshot = try await readConfig(agent: settings.agent)
        guard snapshot.state == settings else { throw WorkspaceClientError.conflict }
        var mappings = snapshot.mappings
        let route = Self.route(name, agent: settings.agent)
        let matching = mappings.indices.filter { mappings[$0] == route }
        if remove {
            guard matching.count == 1, let index = matching.first else { throw WorkspaceClientError.conflict }
            mappings.remove(at: index)
        } else {
            guard mappings.count < 997, mappings.allSatisfy({
                guard let item = $0.object, let path = item["match"]?.object?["path"]?.string,
                      item["id"] != route.object?["id"] else { return false }
                return path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) != name
            }) else { throw WorkspaceClientError.conflict }
            mappings.append(route)
        }
        // A replacement of an array with opaque values could clear existing
        // secrets when an entry changes position. Leave those arrays untouched.
        let encoded = try JSONEncoder().encode(mappings)
        guard !String(decoding: encoded, as: UTF8.self).contains("__OPENCLAW_REDACTED__") else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        let after = try await patch(["hooks": .object(["mappings": .array(mappings)])],
                                    settings: settings, replacing: ["hooks.mappings"])
        guard after.managedRoutes.contains(name) != remove else { throw WorkspaceClientError.outcomeUnknown }
    }
}
