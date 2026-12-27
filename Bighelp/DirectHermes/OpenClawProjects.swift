import Foundation

extension OpenClawGateway {
    /// OpenClaw's registry is shared by the Gateway. Bighelp's active folder
    /// is scoped to this agent on this connection. Never clone a URL or
    /// remove a checkout on behalf of an existing-folder registration.
    func projectRPC(_ method: String, _ params: Object) async throws -> JSON {
        let profile = params["profile"]?.string ?? "default"
        let agent = try await workspace.agentID(profile)
        if method == "projects.list" {
            guard var list = try await workspace.projects(method, params).object else {
                throw DirectHermesError.invalidResponse
            }
            if let id = selectedProjects[agent],
               list["projects"]?.array?.contains(where: { $0.object?["id"] == .string(id) }) != true {
                selectedProjects[agent] = nil
            }
            list["active_id"] = selectedProjects[agent].map(JSON.string) ?? .null
            return .object(list)
        }
        if method == "projects.tree" || method == "projects.project_sessions" {
            return try await projectTree(profile, projectID: method == "projects.tree" ? nil
                                         : OpenClawWorkspace.required(params["project_id"]))
        }
        guard scopes.contains("operator.admin"), methods.contains("projects.list") else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        let before = try await projectRecords(agent)
        let id: String
        let name: String
        let path: String
        if method == "projects.create" {
            guard methods.contains("projects.register"), let folder = params["primary_path"]?.string,
                  params["folders"] == .array([.string(folder)]), params["use"]?.boolean != nil,
                  Set(params.keys).isSubset(of: ["profile", "name", "primary_path", "folders", "use"]) else {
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
            if method == "projects.set_active", Set(params.keys).isSubset(of: ["profile", "id"]) {
                selectedProjects[agent] = id
                return .object(["active_id": .string(id)])
            }
            // The workspace record belongs to the agent. A cloned checkout
            // has a different lifecycle and is managed by OpenClaw.
            guard row["source"] == .string("registered") else {
                throw WorkspaceClientError.unavailable(.unsupportedOperation)
            }
            guard method == "projects.update", methods.contains("projects.rename"),
                  Set(params.keys).isSubset(of: ["profile", "id", "name"]) else {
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
        if params["use"] == .boolean(true) { selectedProjects[agent] = id }
        return confirmed
    }

    private func projectRecords(_ agent: String) async throws -> [Object] {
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
        let groups = Dictionary(grouping: sessions) { $0.row["projectId"]?.string }
        var rows: [JSON] = []
        var scoped: [JSON] = []
        for record in projects {
            let id = try OpenClawWorkspace.required(record["id"])
            if let projectID, projectID != id { continue }
            let chats = groups[id] ?? []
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
                "repos": .array([]), "previewSessions": .array([])]
            row["path"] = record["repoRoot"]
            rows.append(.object(row))
        }
        if projectID != nil {
            guard rows.count == 1 else { throw WorkspaceClientError.conflict }
            return .object(["project": rows[0]])
        }
        return .object(["projects": .array(rows), "scoped_session_ids": .array(scoped)])
    }
}
