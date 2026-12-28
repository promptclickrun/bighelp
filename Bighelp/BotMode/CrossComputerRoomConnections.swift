import Foundation

extension BotModeRoomStore {
    /// Each relay is scoped to the selected workspace's authorization and
    /// connection. A refresh of that same connection retains running turns.
    func configureDirectRooms(workspace: DirectHermesWorkspaceClient, owner: WorkspaceOwner,
                              registry: BighelpHostRegistry, preservingCatalog: Bool) {
        if let rooms = (nativeClient as? HermesHostedRoomClient)?.computerRooms, rooms.isCurrent { return }
        let relay: CrossComputerRooms?
        if let directory = crossComputerRoomsDirectory, let home = registry.selectedHostID,
           let direct = registry.selectedWorkspace?.nativeClient {
            let runner = CrossComputerRoomConnections(registry: registry, home: home, owner: owner, workspace: workspace)
            let stock = direct.openClaw.map { gateway in
                !gateway.methods.contains("bighelp.groups") && gateway.canSend &&
                gateway.methods.isSuperset(of: ["sessions.create", "sessions.patch", "sessions.describe", "chat.abort"])
            } ?? false
            relay = CrossComputerRooms(home: home, scopeID: owner.cacheScopeID, directory: directory,
                deviceOnly: stock, isOpenClaw: { id in registry.hosts.first { $0.id == id }?.isOpenClaw == true },
                scope: runner.scope, current: runner.isCurrent, execute: runner.run)
        } else { relay = nil }
        configureNativeClient(HermesHostedRoomClient(workspace: workspace, owner: owner, computerRooms: relay),
                              preservingCatalog: preservingCatalog)
    }
}

/// Executes exactly one participant's turn on that computer's existing Direct
/// connection. A different computer may never stand in for an unreachable seat.
@MainActor
private final class CrossComputerRoomConnections {
    typealias Object = [String: BighelpJSONValue]
    let registry: BighelpHostRegistry
    let home: UUID
    let owner: WorkspaceOwner
    weak var workspace: DirectHermesWorkspaceClient?
    let reader: RegistryFleetReader

    init(registry: BighelpHostRegistry, home: UUID, owner: WorkspaceOwner, workspace: DirectHermesWorkspaceClient) {
        self.registry = registry
        self.home = home
        self.owner = owner
        self.workspace = workspace
        reader = RegistryFleetReader(registry: registry)
    }

    func isCurrent() -> Bool {
        registry.selectedHostID == home && workspace?.owner == owner
    }

    func scope(_ id: UUID) throws -> String {
        guard isCurrent(), let host = registry.hosts.first(where: { $0.id == id }),
              let saved = registry.workspace(for: host).savedConnection, host.owns(saved),
              let authority = saved.workspaceAuthority else { throw WorkspaceClientError.ownerChanged }
        return authority.cacheScopeID
    }

    func run(_ room: CrossComputerRoom, _ attempt: CrossComputerRoom.Attempt,
             _ turn: CrossComputerRoomTurn, admitted: () throws -> Void) async throws -> String {
        guard room.home == home, room.members.indices.contains(attempt.memberIndex),
              room.members[attempt.memberIndex].memberID == attempt.memberID else {
            throw WorkspaceClientError.ownerChanged
        }
        let member = room.members[attempt.memberIndex]
        let hostID: UUID
        let expected: String
        if let peer = CrossComputerRooms.peerHost(member), peer != home,
           let digest = member.target["capability_digest"]?.string {
            hostID = peer
            expected = digest
        } else {
            guard member.target["kind"] == .string("local") else { throw WorkspaceClientError.ownerChanged }
            hostID = home
            expected = owner.cacheScopeID
        }
        guard try scope(hostID) == expected, let host = registry.hosts.first(where: { $0.id == hostID }) else {
            throw WorkspaceClientError.ownerChanged
        }
        let held = hostID == home ? nil : try await reader.holdWorkspace(hostID)
        defer { held?.release() }
        let store = registry.workspace(for: host)
        let verified = try store.verifiedConnection(for: host, generation: registry.generation)
        let client = verified.client
        let epoch = verified.owner.connectionGeneration
        let valid: @MainActor () -> Bool = { [weak self, weak store, weak client] in
            guard let self, let store, let client, client.isConnected, self.isCurrent(),
                  store.nativeClient === client, store.connectionGeneration == epoch,
                  self.registry.hosts.contains(where: { $0.id == hostID && $0.owns(client.savedConnection) }),
                  client.savedConnection.workspaceAuthority?.cacheScopeID == expected else { return false }
            return true
        }
        func check() throws {
            try Task.checkCancellation()
            guard valid() else { throw WorkspaceClientError.ownerChanged }
        }
        try check()
        if let gateway = client.openClaw {
            guard gateway.canSend, gateway.methods.isSuperset(of: [
                "sessions.create", "sessions.patch", "sessions.describe", "chat.abort"
            ]) else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        }
        let profile = BighelpJSONValue.string(member.profile)
        let create: Object = ["profile": profile, "source": .string(DirectHermesReleaseContract.sessionSource),
            "close_on_disconnect": .boolean(false), "idempotency_key": .string(UUID().uuidString.lowercased())]
        let value: BighelpJSONValue
        do { value = try await client.request("session.create", params: create) }
        catch where DirectHermesReleaseContract.isInvalidRPCParameters(error) {
            try check()
            value = try await client.request("session.create",
                params: DirectHermesReleaseContract.canonicalSessionCreateParameters(create))
        }
        let session = try DirectHermesReleaseContract.decodeResumedSession(value, profile: member.profile)
        let runtime = session.runtimeID
        let identity: Object = ["session_id": .string(runtime), "profile": profile]
        try check()
        guard value.object?["running"] != .boolean(true), value.object?["info"]?.object?["running"] != .boolean(true),
              value.object?["messages"]?.array?.isEmpty != false else { throw WorkspaceClientError.conflict }
        try client.roomTurns.attach(turn, session: runtime)
        defer {
            client.roomTurns.detach(turn, session: runtime)
            if client.isConnected, store.connectionGeneration == epoch {
                Task { @MainActor [weak client] in _ = try? await client?.request("session.close", params: identity) }
            }
        }
        client.advertiseRoomRequests()
        let hidden = try await client.request("session.set_hidden", params: [
            "profile": profile, "session_id": .string(session.storedID), "hidden": .boolean(true)
        ])
        guard hidden.object?["session_key"] == .string(session.storedID), hidden.object?["hidden"] == .boolean(true) else {
            throw WorkspaceClientError.invalidResponse
        }
        try check()
        var parameters = identity
        parameters["text"] = .string(try room.prompt(attempt))
        parameters["submission_id"] = .string(UUID().uuidString.lowercased())
        turn.interrupt = { [weak client, weak store, weak turn] in
            guard let client, let store, let turn, store.nativeClient === client,
                  store.connectionGeneration == epoch, client.isConnected else { throw WorkspaceClientError.ownerChanged }
            var params = identity
            if let generation = turn.generation { params["execution_generation"] = .integer(generation) }
            let response = try await client.request("session.interrupt", params: params)
            guard let receipt = response.object, receipt["ref"]?.object?["session_id"]?.string.map({ $0 == runtime }) ?? true,
                  receipt["status"] == .string("interrupted") ||
                  (receipt["execution_generation"]?.integer != nil && receipt["execution_state"]?.string != nil) else {
                throw WorkspaceClientError.outcomeUnknown
            }
        }
        try admitted()
        let response: BighelpJSONValue
        do {
            response = try await client.request("prompt.submit", params: parameters)
        } catch let error as DirectHermesError where DirectHermesConversationClient.isUnsupportedPromptSubmissionID(error) {
            try check()
            parameters.removeValue(forKey: "submission_id")
            response = try await client.request("prompt.submit", params: parameters)
        }
        try check()
        turn.noteGeneration(response.object?["execution_generation"]?.integer)
        let text = try await turn.wait()
        try check()
        return text
    }
}
