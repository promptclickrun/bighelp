import Foundation
import CryptoKit

/// The Gateway is the sole source of carry-over options. Only copy the
/// checkout path, commit and count, never repository URLs or credentials.
struct OpenClawMoveCheckout: Equatable, Identifiable, Sendable {
    let path: String
    let commit: String
    let unsavedFiles: Int
    var id: String { path }
    var fields: BighelpJSONValue {
        .object(["path": .string(path), "commit": .string(commit), "unsavedFiles": .integer(unsavedFiles)])
    }
}

/// A fresh snapshot per operation keeps concurrent devices and edits isolated.
@MainActor
final class OpenClawProjectState {
    var shared: OpenClawWorkspace.SharedData?
    var entries: Object = [:]

    func persist(_ workspace: OpenClawWorkspace) async throws {
        if let shared { try await workspace.sharedSave(shared, entries) }
    }

    private func sharedKey(_ id: String, _ root: String) -> String {
        SHA256.hash(data: Data((id + "\u{0}" + root).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    var scope = ""
    var defaults = UserDefaults.standard

    func key(_ agent: String, _ id: String, _ root: String) -> String {
        let seed = [scope, agent, id, root].joined(separator: "\u{0}")
        let hash = SHA256.hash(data: Data(seed.utf8)).map { String(format: "%02x", $0) }.joined()
        return "bighelp.openclaw.project." + hash
    }

    func metadata(_ agent: String, _ id: String, _ root: String) -> [String: String] {
        if shared != nil, let value = entries[sharedKey(id, root)] {
            return value.object?.compactMapValues(\.string) ?? [:]
        }
        return defaults.dictionary(forKey: key(agent, id, root)) as? [String: String] ?? [:]
    }

    func set(_ agent: String, _ id: String, _ root: String, _ field: String, _ value: String?) {
        var current = metadata(agent, id, root)
        current[field] = value
        replace(agent, id, root, current)
    }

    func replace(_ agent: String, _ id: String, _ root: String, _ current: [String: String]) {
        if shared != nil {
            entries[sharedKey(id, root)] = .object(current.mapValues(BighelpJSONValue.string))
            return
        }
        let name = key(agent, id, root)
        var names = Set(defaults.stringArray(forKey: namesKey(agent)) ?? [])
        if current.isEmpty {
            defaults.removeObject(forKey: name)
            names.remove(name)
        } else {
            defaults.set(current, forKey: name)
            names.insert(name)
        }
        defaults.set(names.sorted(), forKey: namesKey(agent))
    }

    /// The names of a bot's notes on this device: they are hashes, and `forget` has only the bot.
    private func namesKey(_ agent: String) -> String { key(agent, "names", "") }

    /// A deleted bot's notes, so that a later bot of its name starts with none.
    func forget(_ agent: String) {
        for name in defaults.stringArray(forKey: namesKey(agent)) ?? [] { defaults.removeObject(forKey: name) }
        defaults.removeObject(forKey: namesKey(agent))
    }

    /// The bot's Active Project. The Gateway has no place for it, so it is one more note: no project has an
    /// empty folder.
    func active(_ agent: String) -> String? { metadata(agent, "active", "")["id"] }
    func setActive(_ agent: String, _ id: String?) { replace(agent, "active", "", id.map { ["id": $0] } ?? [:]) }
}

extension OpenClawGateway {
    /// OpenClaw's registry is shared by the Gateway. Bighelp's active folder
    /// belongs to this agent (`OpenClawProjectState.active`). Never clone a URL or
    /// remove a checkout on behalf of an existing-folder registration.
    func projectRPC(_ method: String, _ params: Object) async throws -> JSON {
        let profile = params["profile"]?.string ?? "default"
        let agent = try await workspace.agentID(profile)
        if method == "session.workspace.move" {
            return try await moveSession(params, agent: agent, profile: profile)
        }
        let projectState = try await projectSnapshot(agent)
        if ["projects.list", "projects.get", "projects.for_cwd"].contains(method) {
            return try await projectLookup(method, params, agent: agent, profile: profile, projectState: projectState)
        }
        if method == "projects.tree" || method == "projects.project_sessions" {
            return try await projectTree(profile, projectID: method == "projects.tree" ? nil
                                         : OpenClawWorkspace.required(params["project_id"]))
        }
        // The active project is Bighelp's own note. The rest changes the Gateway.
        guard scopes.contains("operator.admin") || method == "projects.set_active", methods.contains("projects.list") else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        let before = try await projectRecords(agent)
        let id: String
        let name: String
        let path: String
        let description = params["description"]?.string
        if let field = params["description"] {
            guard let description, field == .string(description), description.utf8.count <= 8192,
                  !description.contains("\0") else { throw WorkspaceClientError.invalidRequest }
        }
        if method == "projects.create" {
            guard methods.contains("projects.register"), let folder = params["primary_path"]?.string,
                  params["folders"] == .array([.string(folder)]), params["use"]?.boolean != nil,
                  Set(params.keys).isSubset(of: ["profile", "name", "primary_path", "folders", "use", "description"]) else {
                throw WorkspaceClientError.invalidRequest
            }
            path = try Self.projectRoot(folder)
            name = try Self.registrationName(params["name"])
            guard !before.contains(where: { $0["repoRoot"] == .string(path) }) else {
                throw WorkspaceClientError.conflict
            }
            let created = try await call("projects.register", ["path": .string(path), "name": .string(name)]).object
            guard let result = created?["id"]?.string, !result.isEmpty, result.utf8.count <= 128,
                  created?["source"] == .string("registered"), created?["displayName"] == .string(name),
                  created?["repoRoot"]?.string?.utf8.elementsEqual(path.utf8) == true else {
                throw WorkspaceClientError.outcomeUnknown
            }
            id = result
        } else {
            id = try OpenClawWorkspace.required(params["id"])
            let matches = before.filter { $0["id"] == .string(id) }
            guard matches.count == 1, let row = matches.first, let root = row["repoRoot"]?.string else {
                throw WorkspaceClientError.conflict
            }
            path = try Self.projectRoot(root)
            if ["projects.add_folder", "projects.remove_folder", "projects.set_primary"].contains(method) {
                if method == "projects.set_primary", params["path"] == .string(path),
                   Set(params.keys).isSubset(of: ["profile", "id", "path"]) {
                    projectState.set(agent, id, path, "primary", nil)
                } else {
                    try projectState.changeFolder(method, params, agent: agent, id: id, root: path, registry: before)
                }
                try await projectState.persist(workspace)
                return try await projectRPC("projects.get", ["profile": .string(profile), "id": .string(id)])
            }
            if method == "projects.archive" {
                guard Set(params.keys).isSubset(of: ["profile", "id", "restore"]),
                      let restore = params["restore"]?.boolean else { throw WorkspaceClientError.invalidRequest }
                projectState.set(agent, id, path, "archived", restore ? nil : "1")
                if !restore, projectState.active(agent) == id { projectState.setActive(agent, nil) }
                try await projectState.persist(workspace)
                return try await projectRPC("projects.list", ["profile": .string(profile)])
            }
            if method == "projects.delete" {
                // Never delete a checkout, a cloned repo, or an agent's workspace.
                guard Set(params.keys).isSubset(of: ["profile", "id"]), methods.contains("projects.remove"),
                      row["source"] == .string("registered"), projectState.active(agent) != id else {
                    throw WorkspaceClientError.unavailable(.unsupportedOperation)
                }
                _ = try await call("projects.remove", ["id": .string(id), "deleteCheckout": .boolean(false)])
                guard try await !projectRecords(agent).contains(where: { $0["id"] == .string(id) }) else {
                    throw WorkspaceClientError.outcomeUnknown
                }
                projectState.replace(agent, id, path, [:])
                try await projectState.persist(workspace)
                return .object(["ok": .boolean(true)])
            }
            guard projectState.metadata(agent, id, path)["archived"] == nil else {
                throw WorkspaceClientError.conflict
            }
            if method == "projects.set_active", Set(params.keys).isSubset(of: ["profile", "id"]) {
                projectState.setActive(agent, id)
                try await projectState.persist(workspace)
                return .object(["active_id": .string(id)])
            }
            if method == "projects.update", let description,
               Set(params.keys).isSubset(of: ["profile", "id", "description"]) {
                projectState.set(agent, id, path, "description", description)
                try await projectState.persist(workspace)
                return try await projectRPC("projects.get", ["profile": .string(profile), "id": .string(id)])
            }
            // The workspace record belongs to the agent. A cloned checkout
            // has a different lifecycle and is managed by OpenClaw.
            guard row["source"] == .string("registered") else {
                throw WorkspaceClientError.unavailable(.unsupportedOperation)
            }
            guard method == "projects.update", methods.contains("projects.rename"),
                  Set(params.keys).isSubset(of: ["profile", "id", "name", "description"]) else {
                throw WorkspaceClientError.unavailable(.unsupportedOperation)
            }
            name = try Self.registrationName(params["name"])
            let renamed = try await call("projects.rename", ["projectId": .string(id), "name": .string(name)])
            guard renamed.object?["id"] == .string(id), renamed.object?["displayName"] == .string(name),
                  renamed.object?["repoRoot"]?.string?.utf8.elementsEqual(path.utf8) == true else {
                throw WorkspaceClientError.outcomeUnknown
            }
        }
        let confirmed = try await workspace.projects("projects.get", ["id": .string(id), "profile": .string(profile)])
        guard let row = confirmed.object?["project"]?.object, row["name"] == .string(name),
              row["folders"]?.array?.first?.object?["path"]?.string?.utf8.elementsEqual(path.utf8) == true else {
            throw WorkspaceClientError.outcomeUnknown
        }
        if params["use"] == .boolean(true) { projectState.setActive(agent, id) }
        if let description { projectState.set(agent, id, path, "description", description) }
        if params["use"] == .boolean(true) || description != nil { try await projectState.persist(workspace) }
        return .object(["project": decorateProject(row, agent: agent, registry: before, projectState: projectState)])
    }

    private func decorateProject(_ row: Object, agent: String, registry: [Object], projectState: OpenClawProjectState) -> JSON {
        guard let id = row["id"]?.string, let path = row["folders"]?.array?.first?.object?["path"]?.string else {
            return .object(row)
        }
        let local = projectState.metadata(agent, id, path)
        var record = row
        record["archived"] = .boolean(local["archived"] == "1")
        record["description"] = local["description"].map(JSON.string)
        let linked = projectState.linked(agent, id: id, root: path, registry: registry)
        if !linked.isEmpty {
            let primary = local["primary"].flatMap { linked[$0] == nil ? nil : $0 } ?? path
            record["folders"] = .array(([path] + linked.keys.sorted()).map { folder in
                var item: Object = ["path": .string(folder), "is_primary": .boolean(folder == primary)]
                item["label"] = local["label." + folder].map(JSON.string)
                return .object(item)
            })
        }
        return .object(record)
    }

    private func projectLookup(_ method: String, _ params: Object, agent: String, profile: String,
                               projectState: OpenClawProjectState) async throws -> JSON {
        var result = try await workspace.projects(method, params).object ?? [:]
        if method == "projects.for_cwd", let path = params["cwd"]?.string {
            // OpenClaw creates managed worktrees outside the main checkout.
            // Match only an explicit project reference owned by this agent.
            let worktreeSessions = sessions.values.filter {
                $0.profile == profile && $0.row["worktree"] != nil && $0.summary["cwd"] == .string(path)
            }
            let ids = Set(worktreeSessions.compactMap { $0.row["projectId"]?.string })
            if ids.count == 1, let id = ids.first {
                // A project taken off the computer leaves its chats. They belong to none then.
                var match: JSON = .null
                do {
                    match = try await workspace.projects("projects.get", ["profile": .string(profile), "id": .string(id)])
                } catch WorkspaceClientError.rejected(code: "project_not_found", _) {}
                if let root = match.object?["project"]?.object?["folders"]?.array?.first?.object?["path"],
                   worktreeSessions.allSatisfy({ $0.row["worktree"]?.object?["repoRoot"] == root }) {
                    result["project"] = match.object?["project"]
                }
            }
        }
        if let row = result["project"]?.object {
            var registry: [Object] = []
            if let id = row["id"]?.string, let path = row["folders"]?.array?.first?.object?["path"]?.string,
               projectState.metadata(agent, id, path).keys.contains(where: { $0.hasPrefix("folder.") }) {
                registry = try await projectRecords(agent)
            }
            result["project"] = decorateProject(row, agent: agent, registry: registry, projectState: projectState)
        }
        if method == "projects.list" {
            let records = try OpenClawWorkspace.rows(result["projects"])
            let registry: [Object] = records.compactMap { row in
                guard let id = row["id"], let path = row["folders"]?.array?.first?.object?["path"] else { return nil }
                return ["id": id, "repoRoot": path]
            }
            let rows = records.map { decorateProject($0, agent: agent, registry: registry, projectState: projectState) }
            result["projects"] = .array(rows)
            // One that is archived or gone is no pick. The note stays: a list can be short for a moment.
            let active = projectState.active(agent).map(JSON.string)
            result["active_id"] = active.flatMap { id in
                rows.contains { $0.object?["id"] == id && $0.object?["archived"] == .boolean(false) } ? id : nil
            } ?? .null
        }
        return .object(result)
    }

    func moveDestinations(stored: String, profile: String) async throws -> [String: [OpenClawMoveCheckout]] {
        guard scopes.contains("operator.admin"), methods.isSuperset(of: [
            "projects.moveSessionOptions", "projects.moveSession", "sessions.describe", "projects.list"
        ]) else { return [:] }
        let agent = try await workspace.agentID(profile)
        let session = try await resolve(id: stored, profile: profile)
        guard !session.isProtectedMain else { return [:] }
        try await refresh(session)
        guard !session.isProtectedMain, !session.running, !admitting.contains(stored), session.row["projectId"] == nil else { return [:] }
        let options = try await call("projects.moveSessionOptions", [
            "agentId": .string(agent), "sessionKey": .string(session.key)
        ]).object
        guard options?["available"] == .boolean(true) else { return [:] }
        let candidates = try OpenClawWorkspace.rows(options?["projects"])
        let rows = try await projectRecords(agent)
        let state = try await projectSnapshot(agent)
        var choices: [String: [OpenClawMoveCheckout]] = [:]
        for row in rows {
            guard let id = row["id"]?.string, let root = row["repoRoot"]?.string, row["source"] != .string("workspace"),
                  state.metadata(agent, id, root)["archived"] == nil else { continue }
            let links = state.linked(agent, id: id, root: root, registry: rows)
            let physical = state.metadata(agent, id, root)["primary"].flatMap { links[$0] } ?? id
            guard let candidate = candidates.first(where: { $0["id"] == .string(physical) }) else { continue }
            var seen = Set<String>()
            let options = candidate["checkouts"]?.array ?? []
            guard options.count <= 32 else { throw WorkspaceClientError.invalidResponse }
            choices[id] = options.compactMap { value in
                guard let checkout = value.object, let path = checkout["path"]?.string,
                      (try? Self.projectRoot(path)) != nil, path.utf8.count <= 1024, seen.insert(path).inserted,
                      let commit = checkout["commit"]?.string, [40, 64].contains(commit.count),
                      commit.wholeMatch(of: /[0-9a-f]+/) != nil,
                      let count = checkout["unsavedFiles"]?.integer, count >= 0 else { return nil }
                return OpenClawMoveCheckout(path: path, commit: commit, unsavedFiles: count)
            }
        }
        return choices
    }

    private func moveSession(_ params: Object, agent: String, profile: String) async throws -> JSON {
        guard scopes.contains("operator.admin"),
              methods.isSuperset(of: ["projects.moveSessionOptions", "projects.moveSession", "sessions.describe"]),
              let stored = params["session_key"]?.string, let path = params["cwd"]?.string else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        let session = try await resolve(id: stored, profile: profile)
        guard !session.isProtectedMain else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        guard !session.running, !admitting.contains(stored) else { throw WorkspaceClientError.conflict }
        let projectState = try await projectSnapshot(agent)
        let roots = try await projectRecords(agent).filter { $0["repoRoot"]?.string?.utf8.elementsEqual(path.utf8) == true }
        guard roots.count == 1, let row = roots.first, let id = row["id"]?.string,
              row["source"] != .string("workspace"), projectState.metadata(agent, id, path)["archived"] == nil else {
            throw WorkspaceClientError.conflict
        }
        var move: Object = ["agentId": .string(agent), "sessionKey": .string(session.key)]
        let options = try await call("projects.moveSessionOptions", move).object
        guard options?["available"] == .boolean(true),
              let available = options?["projects"]?.array?.first(where: { $0.object?["id"] == .string(id) })?.object else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        let checkout = params["openclaw_checkout"]?.object
        if let choice = params["openclaw_checkout"] {
            guard let checkout, let selected = checkout["path"]?.string,
                  (try? Self.projectRoot(selected)) != nil, selected.utf8.count <= 1024,
                  available["checkouts"]?.array?.contains(where: {
                      $0 == choice && $0.object?["path"]?.string?.utf8.elementsEqual(selected.utf8) == true
                  }) == true else { throw WorkspaceClientError.conflict }
            move["checkout"] = .string(selected)
        }
        try await refresh(session)
        guard !session.isProtectedMain else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        guard !session.running, !admitting.contains(stored), session.row["projectId"] == nil else {
            throw WorkspaceClientError.conflict
        }
        move["projectId"] = .string(id)
        let moved = try await call("projects.moveSession", move).object
        try await refresh(session)
        if let checkout {
            guard let carried = moved?["carried"]?.object, carried["commit"] == checkout["commit"],
                  carried["unsavedFiles"] == checkout["unsavedFiles"] else { throw WorkspaceClientError.outcomeUnknown }
        }
        guard moved?["status"] == .string("moved"), moved?["projectId"] == .string(id),
              session.row["projectId"] == .string(id), let worktree = session.row["worktree"]?.object,
              worktree["repoRoot"]?.string?.utf8.elementsEqual(path.utf8) == true,
              let branch = moved?["branch"]?.string, worktree["branch"] == .string(branch),
              let folder = session.row["workspaceDir"]?.string else { throw WorkspaceClientError.outcomeUnknown }
        return .object(["cwd": .string(try Self.projectRoot(folder)), "project_id": .string(id), "project_root": .string(path)])
    }

    func projectRecords(_ agent: String) async throws -> [Object] {
        let response = try await call("projects.list", [:])
        return try OpenClawWorkspace.rows(response.object?["projects"]).filter {
            $0["agentId"] == nil || $0["agentId"] == .string(agent)
        }
    }

    private static func projectRoot(_ value: String) throws -> String {
        guard value.hasPrefix("/"), value.utf8.count <= 4096, !value.contains("\\"),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !value.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                .contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw WorkspaceClientError.invalidRequest
        }
        return value
    }

    private static func registrationName(_ value: JSON?) throws -> String {
        let name = try OpenClawWorkspace.required(value)
        guard name.utf8.count <= 128, name.trimmingCharacters(in: .whitespacesAndNewlines) == name,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw WorkspaceClientError.invalidRequest
        }
        return name
    }

    /// Only aggregate sessions visible in this profile's chat inventory.
    /// The Gateway does not supply Hermes repository lanes or PR previews.
    private func projectTree(_ profile: String, projectID: String?) async throws -> JSON {
        let projects = try await projectRecords(workspace.agentID(profile))
        let sessions = try await inventory(profile)
        let groups = Dictionary(grouping: sessions) { session in
            session.row["projectId"]?.string ?? projects.first(where: {
                $0["repoRoot"]?.string != nil && $0["repoRoot"] == session.summary["cwd"]
            })?["id"]?.string
        }
        var rows: [JSON] = []
        var scoped: [JSON] = []
        for record in projects {
            let id = try OpenClawWorkspace.required(record["id"])
            if let projectID, projectID != id { continue }
            let chats = groups[id] ?? []
            let byFolder = Dictionary(grouping: chats) { $0.summary["cwd"]?.string ?? record["repoRoot"]?.string ?? "" }
            let lanes: [JSON] = byFolder.keys.sorted().map { folder in
                let inLane = byFolder[folder] ?? []
                let branch = inLane.first?.row["worktree"]?.object?["branch"]?.string
                var lane: Object = ["id": .string(folder.isEmpty ? id : folder),
                    "isMain": .boolean(record["repoRoot"]?.string == folder), "isKanban": .boolean(false),
                    "label": .string(branch ?? "Checkout"), "sessions": .array(inLane.prefix(5000).map {
                        var row = $0.summary
                        row["git_branch"] = branch.map(JSON.string)
                        return .object(row)
                    })]
                if !folder.isEmpty { lane["path"] = .string(folder) }
                return .object(lane)
            }
            var repository: Object = ["id": .string(id), "label": .string(try OpenClawWorkspace.required(record["displayName"])),
                "sessionCount": .integer(chats.count), "groups": .array(lanes)]
            repository["path"] = record["repoRoot"]
            var cost = 0.0, tokens = 0
            for chat in chats {
                scoped.append(.string(chat.id))
                let sum = tokens.addingReportingOverflow(chat.row["totalTokens"]?.integer ?? 0)
                guard !sum.overflow else { throw DirectHermesError.invalidResponse }
                tokens = sum.partialValue
                cost += chat.row["estimatedCostUsd"]?.number ?? 0
            }
            guard cost.isFinite else { throw DirectHermesError.invalidResponse }
            var row: Object = ["id": .string(id), "label": .string(try OpenClawWorkspace.required(record["displayName"])),
                "isAuto": .boolean(record["source"] == .string("workspace")), "isNoProject": .boolean(false),
                "sessionCount": .integer(chats.count), "totalTokens": .integer(tokens), "totalCostUsd": .number(cost),
                "repos": .array([.object(repository)]),
                "previewSessions": .array(chats.prefix(3).map { .object($0.summary) })]
            row["lastActive"] = chats.first?.summary["last_active"]
            row["path"] = record["repoRoot"]
            rows.append(.object(row))
        }
        if projectID != nil {
            guard rows.count == 1 else { throw WorkspaceClientError.conflict }
            return .object(["project": rows[0]])
        }
        return .object(["projects": .array(rows), "scoped_session_ids": .array(scoped)])
    }

    func projectHTTP(_ request: DirectHermesHTTPRequest) async throws -> JSON {
        if request.path == "/api/profiles/projects/tree", request.method == .get {
            var rows: [JSON] = []
            for bot in try await workspace.roster() {
                let tree = try await projectTree(bot.profile, projectID: nil)
                for var row in try OpenClawWorkspace.rows(tree.object?["projects"]) {
                    let id = try OpenClawWorkspace.required(row["id"])
                    row["id"] = .string("\(bot.id):\(id)")
                    rows.append(.object(row))
                }
            }
            return .object(["projects": .array(rows)])
        }
        if request.path == "/api/profiles/sessions/pull-requests", request.method == .post,
           let ids = request.body?["ids"]?.array, ids.count <= 2000 {
            var results: Object = [:]
            for value in ids {
                guard let id = value.string, let session = sessions[id],
                      let pull = session.row["pullRequest"]?.object, let number = pull["number"]?.integer,
                      number > 0, let url = pull["url"]?.string, url.hasPrefix("https://github.com/") else { continue }
                results[id] = .object(["url": .string(url), "number": .integer(number)])
            }
            return .object(["pull_requests": .object(results)])
        }
        throw DirectHermesError.rpcRejected(code: -32601)
    }
}
