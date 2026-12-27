import Foundation

extension OpenClawGateway {
    /// Only the named bootstrap documents participate. Bind a write to both
    /// the workspace seen on read and the version displayed by this editor.
    func coreFiles(_ action: String, _ input: Object) async throws -> Object {
        guard input["sessionId"] == nil, let profile = input["profile"]?.string else {
            throw WorkspaceClientError.invalidRequest
        }
        let agent = try await workspace.agentID(profile)
        let kinds = ["soul", "user", "memory", "agents"]
        var params: Object = ["agentId": .string(agent)]
        if action == "list" {
            let result = try await call("agents.files.list", params).object
            guard result?["agentId"]?.string == agent, let files = result?["files"]?.array else {
                throw WorkspaceClientError.invalidResponse
            }
            let entries = kinds.compactMap { kind -> JSON? in
                let name = kind.uppercased() + ".md"
                guard let file = files.first(where: { $0.object?["name"]?.string == name })?.object,
                      let missing = file["missing"]?.boolean else { return nil }
                return .object(["kind": .string(kind), "exists": .boolean(!missing)])
            }
            return ["files": .array(entries)]
        }
        guard let kind = input["kind"]?.string, kinds.contains(kind) else { throw WorkspaceClientError.invalidRequest }
        let name = kind.uppercased() + ".md"
        params["name"] = .string(name)
        let key = agent + ":" + kind
        if action == "read" {
            let result = try await call("agents.files.get", params).object
            guard result?["agentId"]?.string == agent, let directory = result?["workspace"]?.string,
                  let file = result?["file"]?.object, file["name"]?.string == name,
                  let missing = file["missing"]?.boolean,
                  missing || (file["content"]?.string != nil && file["hash"]?.string != nil) else {
                throw WorkspaceClientError.invalidResponse
            }
            // The editor treats null as a conditional create.
            let version: JSON = missing ? .null : (file["hash"] ?? .null)
            coreReads[key] = (directory, version)
            return ["text": file["content"] ?? .string(""), "sha256": version, "truncated": .boolean(false)]
        }
        guard action == "write", let text = input["text"]?.string, text.utf8.count <= 524_288 else {
            throw WorkspaceClientError.invalidRequest
        }
        guard scopes.contains("operator.admin"), methods.contains("agents.files.set") else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        guard let (directory, version) = coreReads[key], input["expectedSha256"] == version else {
            throw WorkspaceClientError.conflict
        }
        params["expectedWorkspace"] = .string(directory)
        params["content"] = .string(text)
        if version == .null { params["expectedMissing"] = .boolean(true) }
        else { params["expectedHash"] = version }
        coreReads[key] = nil
        let result: Object?
        do { result = try await call("agents.files.set", params).object }
        catch DirectHermesError.rpcRejected(code: 4091, _) { throw WorkspaceClientError.conflict }
        guard result?["ok"] == .boolean(true), result?["agentId"]?.string == agent,
              let file = result?["file"]?.object, file["name"]?.string == name,
              let hash = file["hash"]?.string else { throw WorkspaceClientError.outcomeUnknown }
        coreReads[key] = (directory, .string(hash))
        return ["sha256": .string(hash)]
    }
}
