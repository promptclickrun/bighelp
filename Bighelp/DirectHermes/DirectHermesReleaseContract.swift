import Foundation

/// Shared Hermes wire contracts. Version metadata never gates connection or
/// features; availability comes from the host's actual capabilities.
enum DirectHermesReleaseContract {
    struct ResumedSession: Equatable, Sendable {
        let runtimeID: String
        let storedID: String
    }

    static func validateHealth(_ value: [String: BighelpJSONValue]) throws {
        guard value["ok"]?.boolean == true, value["auth_required"]?.boolean != nil else {
            throw WorkspaceClientError.authenticationRequired
        }
    }

    static let readOperations: Set<WorkspaceCapability> = [
        .profilesRead, .sessionsRead, .modelsRead, .schedulesRead, .projectsRead,
        .systemStatus, .skillsRead, .usageRead, .logsRead, .memoryRead,
        .personalitiesRead, .toolsetsRead, .pluginsRead, .mcpServersRead, .messagingPlatformsRead,
        .webhooksRead, .configRead, .keysRead, .filesRead, .dashboardRead, .dashboardEdit,
    ]

    /// Operations whose safety depends on the gateway serializing submitters
    /// for one live runtime. Reads, prompt responses, and session controls stay
    /// truthful when a host reports that it does not enforce this behavior.
    static let exclusiveSubmissionOperations: Set<WorkspaceCapability> = [
        .chatSend, .chatQueue, .slashCommands,
    ]

    static let nonSubmissionSessionOperations: Set<WorkspaceCapability> = [
        .canonicalAgentChat, .sessionsCreate, .sessionsEdit, .chatStop,
        .chatSteer, .approvalsRead, .approvalsRespond,
        .clarificationRespond, .subagentsRead, .subagentTail, .subagentStop, .subagentSteer, .attachmentsUpload,
        .sessionModelEdit, .reasoningEdit, .sessionsFork,
    ]

    static let sessionOperations = nonSubmissionSessionOperations.union(exclusiveSubmissionOperations)

    static let profileOperations: Set<WorkspaceCapability> = [
        .profilesCreate, .profilesEdit, .profilesClone, .agentDefaultsEdit,
        .skillsEdit, .personalitiesEdit, .voiceOutput, .configEdit, .keysEdit, .webhooksEdit,
    ]

    static var operationsIndependentOfExclusiveSubmit: Set<WorkspaceCapability> {
        readOperations.union(profileOperations).union(nonSubmissionSessionOperations)
    }

    /// Where Hermes records a chat as coming from. Hermes words the agent's
    /// instructions by it: left out, a chat counts as its terminal UI (no files,
    /// cards or reminders), and "desktop" promises Hermes Desktop's own tools.
    /// The plugin gives the agent bighelp's instructions for this label.
    static let sessionSource = "bighelp"

    /// The canonical gateway accepts `gui` for native app-created chats. Older
    /// Hermes releases accepted Bighelp's private source label, so callers try
    /// that label first and use the canonical parameters after an invalid-params
    /// reply.
    static let canonicalSessionCreationSource = "gui"

    static func canonicalSessionCreateParameters(
        _ legacy: [String: BighelpJSONValue]
    ) -> [String: BighelpJSONValue] {
        var parameters = legacy
        if let intent = parameters.removeValue(forKey: "idempotency_key")?.string {
            parameters["request_id"] = .string(intent)
        }
        if let effort = parameters.removeValue(forKey: "reasoning_effort") {
            parameters["reasoning"] = effort
        }
        if let fast = parameters.removeValue(forKey: "fast")?.boolean {
            // Hermes v1 canonical create names the old fast toggle's two
            // values explicitly. Omitting the false value would otherwise
            // let a profile default silently win over the user's selection.
            parameters["service_tier"] = .string(fast ? "priority" : "normal")
        }
        parameters.removeValue(forKey: "close_on_disconnect")
        parameters["source"] = .string(canonicalSessionCreationSource)
        return parameters
    }

    static func isInvalidRPCParameters(_ error: any Error) -> Bool {
        if case WorkspaceClientError.rejected(code: "invalid_params", _) = error { return true }
        guard case .rpcRejected(let code, let message) = error as? DirectHermesError else { return false }
        // Legacy validation uses 4000. The v1 gateway also uses 4001 for
        // unrelated rejections such as not_found, so its reason must match.
        if code == 4000 { return true }
        guard code == 4001, let reason = message.text?.lowercased() else { return false }
        return reason == "invalid_params" || reason.hasPrefix("invalid_params:")
            || reason == "invalid params" || reason.hasPrefix("invalid params:")
    }

    static func resumeParameters(
        profile: String,
        storedID: String,
        closeOnDisconnect: Bool? = false
    ) -> [String: BighelpJSONValue] {
        var result: [String: BighelpJSONValue] = [
            "session_id": .string(storedID),
            "profile": .string(profile),
            "source": .string(sessionSource),
            "defer_history": .boolean(true),
            "omit_messages": .boolean(true),
        ]
        if let closeOnDisconnect { result["close_on_disconnect"] = .boolean(closeOnDisconnect) }
        return result
    }

    /// Canonical Hermes 1 resume has a closed parameter set. In particular,
    /// `source=bighelp` and the legacy disconnect flag are not part of that
    /// contract; neither is silently sent to a canonical host.
    static func canonicalSessionResumeParameters(
        profile: String,
        storedID: String
    ) -> [String: BighelpJSONValue] {
        [
            "session_id": .string(storedID),
            "profile": .string(profile),
            "defer_history": .boolean(true),
            "omit_messages": .boolean(true),
        ]
    }

    /// Older Hermes builds use the source label to select BigHelp's native
    /// instructions. Canonical Hermes rejects that private label, so start with
    /// the legacy request and fall back only after an invalid-params response
    /// proves the host requires the canonical contract. This preserves the
    /// plugin instructions on older hosts that accept the lean request shape
    /// without rejecting it.
    @MainActor static func resume(
        profile: String,
        storedID: String,
        closeOnDisconnect: Bool? = false,
        request: @MainActor ([String: BighelpJSONValue]) async throws -> BighelpJSONValue
    ) async throws -> BighelpJSONValue {
        do {
            return try await request(resumeParameters(
                profile: profile, storedID: storedID, closeOnDisconnect: closeOnDisconnect
            ))
        } catch {
            guard isInvalidRPCParameters(error) else { throw error }
            return try await request(canonicalSessionResumeParameters(profile: profile, storedID: storedID))
        }
    }

    /// Builds the replay request understood by the canonical gateway. The
    /// epoch is omitted on the first probe because there is no server epoch to
    /// validate yet. Supplying it on later probes keeps a restarted gateway
    /// from treating a retained sequence as belonging to the wrong ring.
    static func sessionEventsParameters(
        sessionID: String,
        lastSeen: Int,
        replayEpoch: String,
        profile: String? = nil
    ) -> [String: BighelpJSONValue] {
        var parameters: [String: BighelpJSONValue] = [
            "session_id": .string(sessionID),
            "last_seen": .integer(lastSeen),
        ]
        if let profile, !profile.isEmpty { parameters["profile"] = .string(profile) }
        if !replayEpoch.isEmpty { parameters["replay_epoch"] = .string(replayEpoch) }
        return parameters
    }

    /// Decode only the identity needed to transfer a retained client to the
    /// runtime returned by `session.resume`. The returned durable ID may be a
    /// compaction successor of the requested ID and is therefore authoritative.
    static func decodeResumedSession(_ value: BighelpJSONValue, profile: String) throws -> ResumedSession {
        guard let object = value.object,
              let runtimeID = object["session_id"]?.string,
              !runtimeID.isEmpty, runtimeID.utf8.count <= 512,
              let info = object["info"]?.object else {
            throw WorkspaceClientError.invalidResponse
        }
        if let profileValue = info["profile_name"] {
            guard let returnedProfile = profileValue.string,
                  DirectHermesSessionValidation.same(returnedProfile, profile) else {
                throw WorkspaceClientError.invalidResponse
            }
        }
        try DirectHermesSessionValidation.coordinate(runtimeID)

        var storedValues: [String] = []
        for key in ["session_key", "stored_session_id", "resumed"] {
            guard let value = object[key] else { continue }
            guard let stored = value.string else { throw WorkspaceClientError.invalidResponse }
            storedValues.append(stored)
        }
        guard let storedID = storedValues.first, !storedID.isEmpty,
              storedID.utf8.count <= 512,
              storedValues.allSatisfy({ DirectHermesSessionValidation.same($0, storedID) }) else {
            throw WorkspaceClientError.invalidResponse
        }
        try DirectHermesSessionValidation.coordinate(storedID)
        if let running = object["running"], running.boolean == nil {
            throw WorkspaceClientError.invalidResponse
        }
        return ResumedSession(runtimeID: runtimeID, storedID: storedID)
    }
}
