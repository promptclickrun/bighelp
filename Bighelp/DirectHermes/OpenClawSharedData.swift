import Foundation

extension OpenClawWorkspace {
    struct SharedData {
        let agent: String
        let item: String
        let revision: Int
        let value: Object?
        let hasAvatar: Bool?
    }

    /// Older Gateways keep local presentation settings. Once a Gateway
    /// advertises shared storage, a failed write must never look successful.
    func sharedRead(_ agent: String, _ item: String) async throws -> SharedData? {
        guard sharedAvailable else { return nil }
        let result = try await call("bighelp.preferences", ["agent": .string(agent), "item": .string(item)]).object
        guard let result, let revision = result["revision"]?.integer, (0..<Int.max).contains(revision),
              revision == 0 ? result["value"] == .null : result["value"]?.object != nil else {
            throw DirectHermesError.invalidResponse
        }
        return SharedData(agent: agent, item: item, revision: revision, value: result["value"]?.object,
                          hasAvatar: result["hasAvatar"]?.boolean)
    }

    func sharedSave(_ before: SharedData, _ value: Object) async throws {
        let result = try await call("bighelp.preferences", [
            "agent": .string(before.agent), "item": .string(before.item),
            "revision": .integer(before.revision), "value": .object(value)
        ]).object
        if result?["conflict"] == .boolean(true) { throw WorkspaceClientError.conflict }
        guard result?["revision"]?.integer == before.revision + 1 else { throw WorkspaceClientError.outcomeUnknown }
    }
}

extension OpenClawGateway {
    func projectSnapshot(_ agent: String) async throws -> OpenClawProjectState {
        guard let data = try await workspace.sharedRead(agent, "projects") else { return projectState }
        let snapshot = OpenClawProjectState()
        snapshot.shared = data
        snapshot.entries = data.value ?? [:]
        snapshot.defaults = projectState.defaults
        snapshot.scope = projectState.scope
        return snapshot
    }
}
