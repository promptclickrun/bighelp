import Foundation
import CryptoKit

extension WorkspaceOwner {
    /// The computer is an OpenClaw Gateway (`DirectHermesSavedConnection.isOpenClaw`).
    var isOpenClaw: Bool { authority.providerID == "openclaw" }
}

/// What the app says where an OpenClaw computer needs Bighelp's optional plugin. That plugin is set up on
/// the computer by hand, so Hermes' words there ("Update the plugin in Settings", "a newer Hermes") name
/// steps nobody can take on OpenClaw.
enum OpenClawPlugin {
    enum Feature: CaseIterable, Sendable {
        case boards, bigFiles, photoActions, geminiLive
    }

    static let guide = URL(string: "https://github.com/promptclickrun/bighelp/blob/main/openclaw/README.md")
    static let guideTitle = String(localized: "Optional OpenClaw plugin setup")
    /// Where the setup guide is from a place that shows words only.
    static let whereToGetIt = String(localized: "This computer's page in Settings has the setup guide.")

    static func needed(for feature: Feature) -> String {
        switch feature {
        case .boards: String(localized: "Feed, Ideas and Goals come with the optional Bighelp plugin for OpenClaw.")
        case .bigFiles:
            String(localized: "Files over 8 MB need the optional Bighelp plugin for OpenClaw on this computer, with allowWorkspaceWrites on.")
        case .photoActions: String(localized: "Photo actions need the optional Bighelp plugin for OpenClaw on this computer.")
        case .geminiLive:
            String(localized: "Gemini Live needs the optional Bighelp plugin for OpenClaw on this computer, with liveVoice on.")
        }
    }

    /// The same, with where to get it.
    static func explanation(for feature: Feature) -> String { needed(for: feature) + " " + whereToGetIt }
}

extension OpenClawWorkspace {
    struct Bootstrap {
        let agent: String
        let workspace: String
        let file: String
        let digest: String?
        let content: String

        func matches(_ other: Bootstrap) -> Bool {
            agent == other.agent && workspace.utf8.elementsEqual(other.workspace.utf8)
                && file == other.file && digest == other.digest
        }
    }

    /// Bind a read/write pair to both the observed workspace and file hash.
    /// A workspace change under the same agent ID must invalidate an edit.
    func bootstrap(_ id: String, _ name: String) async throws -> Bootstrap {
        let result = try await call("agents.files.get", ["agentId": .string(id), "name": .string(name)]).object
        guard result?["agentId"] == .string(id), let path = result?["workspace"]?.string, !path.isEmpty,
              let file = result?["file"]?.object, file["name"] == .string(name),
              let missing = file["missing"]?.boolean, missing || file["content"]?.string != nil,
              missing || file["hash"]?.string?.isEmpty == false, file["truncated"] != .boolean(true) else {
            throw WorkspaceClientError.invalidResponse
        }
        let content = missing ? "" : file["content"]?.string ?? ""
        guard content.utf8.count <= 524288 else { throw WorkspaceClientError.capacityExceeded }
        return Bootstrap(agent: id, workspace: path, file: name, digest: missing ? nil : file["hash"]?.string, content: content)
    }

    func writeBootstrap(_ before: Bootstrap, text: String) async throws {
        guard text.utf8.count <= 524288 else { throw WorkspaceClientError.capacityExceeded }
        var request: Object = ["agentId": .string(before.agent), "name": .string(before.file),
            "expectedWorkspace": .string(before.workspace), "content": .string(text)]
        if let digest = before.digest { request["expectedHash"] = .string(digest) }
        else { request["expectedMissing"] = .boolean(true) }
        let receipt: Object?
        do { receipt = try await call("agents.files.set", request).object }
        catch DirectHermesError.rpcRejected(code: 4091, _) { throw WorkspaceClientError.conflict }
        guard receipt?["ok"] == .boolean(true), receipt?["agentId"] == .string(before.agent),
              receipt?["file"]?.object?["name"] == .string(before.file) else {
            throw WorkspaceClientError.outcomeUnknown
        }
        let verified = try await bootstrap(before.agent, before.file)
        guard verified.digest != nil, verified.workspace.utf8.elementsEqual(before.workspace.utf8),
              verified.content.utf8.elementsEqual(text.utf8) else { throw WorkspaceClientError.outcomeUnknown }
    }

    /// Snapshot before creating anything. Avoid copying credentials, routing
    /// policy, local executables, or hidden state from another workspace.
    func cloneSource(_ profile: String) async throws -> [Bootstrap] {
        let id = try await agentID(profile)
        var result: [Bootstrap] = []
        for name in ["SOUL.md", "AGENTS.md", "USER.md", "MEMORY.md"] {
            let file = try await bootstrap(id, name)
            if let first = result.first, !first.workspace.utf8.elementsEqual(file.workspace.utf8) {
                throw WorkspaceClientError.conflict
            }
            result.append(file)
        }
        return result
    }

    func applyClone(_ source: [Bootstrap], destination: String, directory: String) async throws {
        guard !directory.isEmpty, source.allSatisfy({ $0.agent != destination && $0.workspace != directory }) else {
            throw WorkspaceClientError.outcomeUnknown
        }
        for file in source where file.digest != nil {
            let current = try await bootstrap(file.agent, file.file)
            guard file.matches(current) else { throw WorkspaceClientError.conflict }
            let target = try await bootstrap(destination, file.file)
            guard target.workspace.utf8.elementsEqual(directory.utf8) else { throw WorkspaceClientError.conflict }
            try await writeBootstrap(target, text: file.content)
        }
    }

    /// Never copy an entire settings section. A sandbox may include mounts,
    /// and a memory provider may point to a shared database or external path.
    static func copyablePolicy(_ source: Object) -> Object {
        var policy: Object = [:]
        if let model = source["model"]?.string { policy["model"] = .string(model) }
        if let skills = source["skills"]?.array, skills.allSatisfy({ $0.string != nil }) {
            policy["skills"] = .array(skills)
        }
        let fields: [String: Set<String>] = [
            "model": ["primary", "fallbacks"],
            "tools": ["profile", "allow", "alsoAllow", "deny"],
            "sandbox": ["mode", "scope", "workspaceAccess"],
            "subagents": ["allowAgents", "model", "thinking", "maxConcurrent", "maxSpawnDepth", "maxChildrenPerAgent"],
            "memorySearch": ["enabled"]
        ]
        for (section, keys) in fields {
            guard let config = source[section]?.object else { continue }
            var values = config.filter { keys.contains($0.key) && $0.value.object == nil }
            if section == "sandbox", values["scope"] == .string("shared") {
                values["scope"] = .string("agent")
            }
            if section == "subagents", let model = config["model"]?.object {
                let selection = model.filter { ["primary", "fallbacks"].contains($0.key) }
                if !selection.isEmpty { values["model"] = .object(selection) }
            }
            if !values.isEmpty { policy[section] = .object(values) }
        }
        return policy
    }

    /// Use Gateway merge-by-id and an exact base hash. Exclude identity,
    /// other agents' directories, routing, secrets and ownership grants.
    func copyPolicy(from: String, to: String) async throws {
        let config = try await call("config.get", [:]).object
        guard config?["valid"] == .boolean(true), let hash = config?["hash"]?.string,
              let agents = config?["sourceConfig"]?.object?["agents"]?.object else { throw WorkspaceClientError.conflict }
        let keyed = agents["entries"]?.object != nil
        func entry(_ agents: Object, id: String) -> Object? {
            if keyed { return agents["entries"]?.object?[id]?.object }
            return agents["list"]?.array?.first(where: { $0.object?["id"] == .string(id) })?.object
        }
        guard entry(agents, id: to) != nil, let source = entry(agents, id: from) else {
            throw WorkspaceClientError.conflict
        }
        var agent = Self.copyablePolicy(source)
        guard !agent.isEmpty else { return }
        if !keyed { agent["id"] = .string(to) }
        let updates: Object = keyed ? ["entries": .object([to: .object(agent)])] : ["list": .array([.object(agent)])]
        let patch: JSON = .object(["agents": .object(updates)])
        let raw = String(decoding: try JSONEncoder().encode(patch), as: UTF8.self)
        guard !raw.contains("__OPENCLAW_REDACTED__") else { throw WorkspaceClientError.invalidRequest }
        let saved = try await call("config.patch", ["baseHash": .string(hash), "raw": .string(raw),
                                                   "response": .string("summary")])
        let after = try await call("config.get", [:])
        guard saved.object?["ok"] == .boolean(true),
              let rows = after.object?["sourceConfig"]?.object?["agents"]?.object,
              let copy = entry(rows, id: to),
              agent.allSatisfy({ copy[$0.key] == $0.value }) else { throw WorkspaceClientError.outcomeUnknown }
    }

    // Keep the user's original SOUL.md bytes intact.
    private static let personalityHeader = "\n\n<!-- bighelp:personality "
    private static let personalityEnd = "\n<!-- /bighelp:personality -->"
    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func personalityParts(_ content: String) throws -> (base: String, name: String, prompt: String) {
        guard let marker = content.range(of: personalityHeader) else { return (content, "", "") }
        let suffix = content[marker.upperBound...]
        guard let end = suffix.range(of: " -->\n"), suffix.hasSuffix(personalityEnd) else {
            throw WorkspaceClientError.conflict
        }
        let parts = suffix[..<end.lowerBound].split(separator: " ")
        let prompt = String(suffix[end.upperBound...].dropLast(personalityEnd.count))
        guard parts.count == 2, digest(prompt) == parts[1], !prompt.contains(personalityHeader) else {
            throw WorkspaceClientError.conflict
        }
        return (String(content[..<marker.lowerBound]), String(parts[0]), prompt)
    }

    private func libraryURL(_ id: String) throws -> URL? {
        guard let scope else { return nil }
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true)
        let folder = base.appendingPathComponent("OpenClawPersonalities", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(Self.digest(scope + "/" + id) + ".json")
    }

    func forgetPersonalities(of id: String) {
        personalityLibrary[id] = nil
        personalityReads[id] = nil
        if let file = try? libraryURL(id) { try? FileManager.default.removeItem(at: file) }
    }

    private func definitions(_ id: String) throws -> Object {
        guard let file = try libraryURL(id) else { return personalityLibrary[id] ?? [:] }
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        let bytes = try Data(contentsOf: file)
        guard bytes.count <= 1048576 else { throw WorkspaceClientError.capacityExceeded }
        return try JSONDecoder().decode(Object.self, from: bytes)
    }

    func personalities(_ params: Object, canEdit: Bool) async throws -> Object {
        let profile = try Self.required(params["profile"])
        let id = try await agentID(profile)
        let action = try Self.required(params["action"])
        let current = try await bootstrap(id, "SOUL.md")
        let parsed = try Self.personalityParts(current.content)
        let shared = try await sharedRead(id, "personalities")
        var library = try shared?.value ?? definitions(id)
        if !parsed.name.isEmpty, library[parsed.name]?.object?["system_prompt"] != .string(parsed.prompt) {
            library[parsed.name] = .object(["system_prompt": .string(parsed.prompt)])
        }
        if action == "load" {
            personalityReads[id] = (current, library)
            return ["display": .object(["personality": .string(parsed.name)]), "personalities": .object(library)]
        }
        guard canEdit else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        guard let (previous, old) = personalityReads.removeValue(forKey: id), previous.matches(current),
              old == library, let config = params["config"]?.object else { throw WorkspaceClientError.conflict }
        var active = parsed.name
        switch action {
        case "save":
            guard let entries = config["agent"]?.object?["personalities"]?.object, entries.count == 1,
                  let (name, value) = entries.first,
                  name.range(of: "^[a-z0-9][a-z0-9_-]{0,63}$", options: .regularExpression) != nil,
                  let prompt = value.object?["system_prompt"]?.string, !prompt.isEmpty, prompt.utf8.count <= 20000,
                  !prompt.contains("<!-- bighelp:personality"), !prompt.contains(Self.personalityEnd)
            else { throw WorkspaceClientError.invalidRequest }
            library[name] = value
        case "activate":
            guard let name = params["name"]?.string, name.isEmpty || library[name] != nil,
                  config["display"]?.object?["personality"] == .string(name) else { throw WorkspaceClientError.invalidRequest }
            active = name
        default: throw WorkspaceClientError.invalidRequest
        }
        let bytes = try JSONEncoder().encode(library)
        guard bytes.count <= 1048576 else { throw WorkspaceClientError.capacityExceeded }
        var content = parsed.base
        if !active.isEmpty {
            guard let prompt = library[active]?.object?["system_prompt"]?.string else {
                throw WorkspaceClientError.invalidResponse
            }
            content += Self.personalityHeader + active + " " + Self.digest(prompt) + " -->\n" + prompt + Self.personalityEnd
        }
        if !content.utf8.elementsEqual(current.content.utf8) { try await writeBootstrap(current, text: content) }
        if let shared { try await sharedSave(shared, library) }
        else if let file = try libraryURL(id) {
            #if os(iOS) || os(visionOS)
            try bytes.write(to: file, options: [.atomic, .completeFileProtection])
            #else
            try bytes.write(to: file, options: .atomic)
            #endif
        } else { personalityLibrary[id] = library }
        return ["ok": .boolean(true)]
    }
}

// MARK: Teamwork

/// Settings › Teamwork is the Gateway's own agent-to-agent setting: with it on, a bot may run
/// another bot's chat and wait for its answer (`sessions_send`). The Gateway shows and saves that
/// part of its config only for an admin pairing, so any other pairing gets no answer to guess from.
extension OpenClawGateway {
    func team(_ payload: Object) async throws -> Object {
        guard scopes.contains("operator.admin"), methods.isSuperset(of: ["config.get", "config.patch"]) else {
            throw WorkspaceClientError.unavailable(.permissionRequired)
        }
        func config() async throws -> Object {
            guard let current = try await call("config.get", [:]).object, current["valid"] == .boolean(true) else {
                throw WorkspaceClientError.invalidResponse
            }
            return current
        }
        if let enabled = payload["enabled"]?.boolean {
            let current = try await config()
            guard let hash = current["hash"]?.string, !hash.isEmpty, current["applyFailed"] != .boolean(true),
                  current["appliedConfigHash"] == nil || current["configRevisionHash"] == current["appliedConfigHash"] else {
                throw WorkspaceClientError.conflict
            }
            // Only the switch. Who may message whom (`allow`) stays as the Gateway's owner set it.
            let result = try await call("config.patch", ["baseHash": .string(hash), "response": .string("summary"),
                "raw": .string(#"{"tools":{"agentToAgent":{"enabled":\#(enabled)}}}"#)]).object
            guard result?["ok"] == .boolean(true), result?["restartPending"] != .boolean(true) else {
                throw WorkspaceClientError.outcomeUnknown
            }
        }
        let policy = try await config()["config"]?.object?["tools"]?.object?["agentToAgent"]?.object
        // On until someone turns it off. An empty `allow` is no list at all.
        let enabled = policy?["enabled"]?.boolean ?? true
        let allowed = (policy?["allow"]?.array?.compactMap(\.string) ?? []).map { $0.lowercased() }
        func takesPart(_ id: String) -> Bool {
            allowed.isEmpty || allowed.contains { pattern in
                guard pattern.contains("*") else { return pattern == id.lowercased() }
                let expression = NSRegularExpression.escapedPattern(for: pattern).replacingOccurrences(of: "\\*", with: ".*")
                return id.lowercased().range(of: "^" + expression + "$", options: .regularExpression) != nil
            }
        }
        let agents = try await workspace.roster(refresh: true)
        return ["enabled": .boolean(enabled),
                "agents": .array(agents.map { agent in
                    let name = [agent.row["name"]?.string, agent.row["identity"]?.object?["name"]?.string]
                        .compactMap { $0 }.first { !$0.isEmpty } ?? agent.id
                    return .object(["id": .string(agent.profile), "name": .string(String(name.prefix(120))),
                                    "role": .string(agent.row["description"]?.string ?? "")])
                }),
                "reached": .array(enabled ? agents.filter { takesPart($0.id) }.map { .string($0.profile) } : []),
                "failed": .array([]), "peers": .array([])]
    }
}
