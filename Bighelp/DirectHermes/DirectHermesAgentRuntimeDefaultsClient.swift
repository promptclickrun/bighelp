import Foundation

@MainActor
final class DirectHermesAgentRuntimeDefaultsClient: AgentRuntimeDefaultsConfirmingClient {
    private struct Snapshot {
        let defaults: AgentRuntimeDefaults
        let support: AgentRuntimeDefaultsSupport
        var gateway: OpenClawAdministration.Settings?
        var socket: String?
    }

    private let service: DirectHermesAgentProfileService
    private let now: @MainActor () -> Date
    private var baselines: [String: Snapshot] = [:]
    private var providerCache: [String: [BighelpLinkModelProvider]] = [:]
    private var providerCacheFetchedAt: [String: Date] = [:]
    private var gatewayCatalogRevision: UUID?
    /// The catalog read in flight for each agent, by its own ID: only that read fills the cache or clears this.
    private var providerLoads: [String: (id: UUID, task: Task<[BighelpLinkModelProvider], any Error>)] = [:]
    static let providerCacheLifetime: TimeInterval = 60
    private var confirmation: AgentRuntimeDefaultsSaveConfirmation?
    private var confirmationExpiresAt: Date?
    private var isSaving = false

    init(workspace: any WorkspaceOperationPerforming, owner: WorkspaceOwner,
         currentOwner: @escaping @MainActor () -> WorkspaceOwner?,
         now: @escaping @MainActor () -> Date = Date.init) {
        service = DirectHermesAgentProfileService(workspace: workspace, owner: owner, currentOwner: currentOwner)
        self.now = now
    }

    func loadCatalog(agentID: String) async throws -> AgentRuntimeDefaultsCatalog {
        async let snapshotTask = readSnapshot(agentID: agentID)
        async let providersTask = loadModelProviders(agentID: agentID)
        let snapshot = try await snapshotTask
        let providers = try await providersTask
        baselines[agentID] = snapshot
        return AgentRuntimeDefaultsCatalog(defaults: snapshot.defaults, providers: providers, support: snapshot.support)
    }

    func loadDefaults(agentID: String) async throws -> AgentRuntimeDefaults {
        let snapshot = try await readSnapshot(agentID: agentID)
        baselines[agentID] = snapshot
        return snapshot.defaults
    }

    func loadModelProviders(agentID: String) async throws -> [BighelpLinkModelProvider] {
        _ = try DirectHermesAgentProfileService.profileIdentifier(agentID)
        if let cached = cachedModelProviders(agentID: agentID) { return cached }
        // Callers at the same time share one read. Each checks the owner again once it has the answer,
        // as `service.request` does for its own caller: the connection, or the caller, may have gone
        // while it waited.
        if let flight = providerLoads[agentID] {
            let providers = try await flight.task.value
            try service.requireOwner()
            return providers
        }
        let id = UUID()
        let task = Task { @MainActor [service] in
            let response = try await service.request(
                .modelOptions,
                ["profile": .string(agentID)],
                capability: .modelsRead,
                profileID: agentID
            )
            return try Self.decodeModelProviders(response)
        }
        providerLoads[agentID] = (id, task)
        defer { if providerLoads[agentID]?.id == id { providerLoads[agentID] = nil } }
        let providers = try await task.value
        try service.requireOwner()
        if let workspace = service.workspace as? DirectHermesWorkspaceClient, workspace.usesOpenClaw,
           gatewayCatalogRevision != workspace.openClawModelCatalogRevision {
            // The account or catalog changed while this read was in flight.
            _ = cachedModelProviders(agentID: agentID)
            return providers
        }
        // A save since it started (`invalidateProviderCache`) retired this read: its answer isn't kept.
        if providerLoads[agentID]?.id == id {
            providerCache[agentID] = providers
            providerCacheFetchedAt[agentID] = now()
        }
        return providers
    }

    /// Hermes' model catalog (`model.options`), read so the picker always has it: a provider
    /// or model the app can't use (a malformed row, a name it couldn't send back, a repeat)
    /// costs only itself, never the list. Real catalogs are big and untidy: one Azure AI
    /// Foundry provider lists 482 models, 17 of them twice. The reply's size limit bounds it.
    static func decodeModelProviders(_ response: [String: BighelpJSONValue]) throws -> [BighelpLinkModelProvider] {
        guard let values = response["providers"]?.array else { throw WorkspaceClientError.invalidResponse }
        var providers: [BighelpLinkModelProvider] = []
        var providerIDs = Set<String>()
        for value in values {
            guard let row = value.object, let id = row["slug"]?.string,
                  (try? WorkspaceAuthority.validateIdentifier(id, maximumBytes: 128)) != nil,
                  providerIDs.insert(id).inserted else { continue }
            let name = row["name"]?.string.flatMap { try? DirectHermesAgentProfileService.text($0, maximumBytes: 800) }
            var modelIDs = Set<String>()
            let models = (row["models"]?.array ?? []).compactMap { value -> String? in
                guard let model = value.string, (try? WorkspaceAuthority.validateIdentifier(model, maximumBytes: 256)) != nil,
                      modelIDs.insert(model).inserted else { return nil }
                return model
            }
            let unavailable = Set((row["unavailable_models"]?.array ?? []).compactMap(\.string))
            providers.append(BighelpLinkModelProvider(
                id: id, name: name.flatMap { $0.isEmpty ? nil : $0 } ?? id,
                isCurrent: row["is_current"]?.boolean ?? false, isCustom: row["is_user_defined"]?.boolean ?? false,
                models: models.filter { !unavailable.contains($0) },
                fastModeModels: row["capabilities"]?.object.map { capabilities in
                    Set(models.filter { capabilities[$0]?.object?["fast"]?.boolean == true })
                },
                plan: ModelProviderPlan(row: row)
            ))
        }
        return providers
    }

    func cachedModelProviders(agentID: String) -> [BighelpLinkModelProvider]? {
        if let workspace = service.workspace as? DirectHermesWorkspaceClient, workspace.usesOpenClaw {
            let revision = workspace.openClawModelCatalogRevision
            if gatewayCatalogRevision != revision {
                gatewayCatalogRevision = revision
                for flight in providerLoads.values { flight.task.cancel() }
                providerLoads.removeAll()
                providerCache.removeAll()
                providerCacheFetchedAt.removeAll()
            }
        }
        guard service.currentOwner() == service.owner, service.workspace.owner == service.owner,
              let fetchedAt = providerCacheFetchedAt[agentID],
              now().timeIntervalSince(fetchedAt) >= 0,
              now().timeIntervalSince(fetchedAt) < Self.providerCacheLifetime else { return nil }
        return providerCache[agentID]
    }

    func saveDefaults(_ defaults: AgentRuntimeDefaults, agentID: String) async throws {
        try await save(defaults, agentID: agentID, confirmed: false)
    }

    func saveDefaults(_ defaults: AgentRuntimeDefaults, agentID: String,
                      confirmation: AgentRuntimeDefaultsSaveConfirmation) async throws {
        guard self.confirmation == confirmation, confirmation.agentID == agentID,
              confirmation.defaults == defaults, let expiresAt = confirmationExpiresAt,
              expiresAt > Date.now else { throw WorkspaceClientError.conflict }
        self.confirmation = nil
        confirmationExpiresAt = nil
        try await save(defaults, agentID: agentID, confirmed: true)
    }

    private func save(_ desired: AgentRuntimeDefaults, agentID: String, confirmed: Bool) async throws {
        guard !isSaving, let baseline = baselines[agentID] else { throw WorkspaceClientError.conflict }
        try service.requireCapability(.agentDefaultsEdit, profileID: agentID)
        isSaving = true
        defer { isSaving = false }
        let current = try await readSnapshot(agentID: agentID)
        guard current.defaults == baseline.defaults, current.support == baseline.support,
              current.socket == baseline.socket, current.gateway?.hash == baseline.gateway?.hash else {
            throw WorkspaceClientError.conflict
        }
        // The catalog to check against: a save before this one, from the same page too, retired the cached copy.
        let providers = try await loadModelProviders(agentID: agentID)
        try validate(desired, baseline: current, providers: providers)
        if let state = current.gateway {
            try await saveGateway(desired, baseline: current, settings: state, agentID: agentID, confirmed: confirmed)
            return
        }
        let mainModelChanged = desired.mainChats.providerID != current.defaults.mainChats.providerID
            || desired.mainChats.modelID != current.defaults.mainChats.modelID
        let mainReasoningChanged = desired.mainChats.reasoningEffort != current.defaults.mainChats.reasoningEffort
        let fastModeChanged = desired.mainChats.fastMode != current.defaults.mainChats.fastMode
        var childConfig = Self.childChanges(desired, old: current.defaults)
        if mainReasoningChanged, desired.mainChats.reasoningEffort.isEmpty {
            childConfig["agent"] = .object(["reasoning_effort": .string("")])
        }
        guard mainModelChanged || mainReasoningChanged || fastModeChanged || !childConfig.isEmpty else { return }
        var didSubmitMutation = false
        do {
            if mainModelChanged {
                var payload: [String: BighelpJSONValue] = [
                    "name": .string(agentID), "provider": .string(desired.mainChats.providerID),
                    "model": .string(desired.mainChats.modelID)
                ]
                if confirmed { payload["confirm_expensive_model"] = .boolean(true) }
                didSubmitMutation = true
                let response = try await service.request(.profilesConfigure, payload,
                                                         capability: .agentDefaultsEdit, profileID: agentID)
                if response["confirm_required"]?.boolean == true {
                    guard !confirmed, let message = response["confirm_message"]?.string, !message.isEmpty else {
                        throw WorkspaceClientError.invalidResponse
                    }
                    _ = try DirectHermesAgentProfileService.text(message, maximumBytes: 4_096)
                    let token = AgentRuntimeDefaultsSaveConfirmation(
                        id: UUID(), agentID: agentID, defaults: desired, message: message
                    )
                    confirmation = token
                    confirmationExpiresAt = Date.now.addingTimeInterval(300)
                    throw AgentRuntimeDefaultsConfirmationRequired(confirmation: token)
                }
                guard response["applied"]?.object?["model"]?.boolean == true else {
                    throw WorkspaceClientError.rejected(code: nil)
                }
            }
            if mainReasoningChanged, !desired.mainChats.reasoningEffort.isEmpty {
                didSubmitMutation = true
                let result = try await service.request(.configSet, [
                    "profile": .string(agentID), "key": .string("reasoning"),
                    "value": .string(desired.mainChats.reasoningEffort), "scope": .string("global")
                ], capability: .agentDefaultsEdit, profileID: agentID)
                guard result["key"]?.string == "reasoning",
                      try Self.effort(result["value"]) == desired.mainChats.reasoningEffort else {
                    throw WorkspaceClientError.invalidResponse
                }
            }
            if fastModeChanged {
                didSubmitMutation = true
                // No session ID: the host writes this profile's default, never
                // a currently open conversation's explicit override.
                let result = try await service.request(.configSet, [
                    "profile": .string(agentID), "key": .string("fast"),
                    "value": .string(desired.mainChats.fastMode.value), "scope": .string("global")
                ], capability: .agentDefaultsEdit, profileID: agentID)
                guard result["key"]?.string == "fast", let value = result["value"]?.string,
                      FastMode(value) == desired.mainChats.fastMode else {
                    throw WorkspaceClientError.outcomeUnknown
                }
            }
            if !childConfig.isEmpty {
                didSubmitMutation = true
                let result = try await service.request(.agentDefaultsSet, [
                    "profile": .string(agentID), "config": .object(childConfig)
                ], capability: .agentDefaultsEdit, profileID: agentID)
                guard result["ok"]?.boolean == true else { throw WorkspaceClientError.rejected(code: nil) }
            }
            let verified = try await readSnapshot(agentID: agentID)
            baselines[agentID] = verified
            invalidateProviderCache(agentID: agentID)
            guard verified.defaults == desired else {
                throw AgentRuntimeDefaultsPartialSaveError(committed: verified.defaults)
            }
        } catch let required as AgentRuntimeDefaultsConfirmationRequired {
            throw required
        } catch let partial as AgentRuntimeDefaultsPartialSaveError {
            throw partial
        } catch {
            try service.requireOwner()
            guard didSubmitMutation else { throw error }
            invalidateProviderCache(agentID: agentID)
            let verified: Snapshot
            do { verified = try await readSnapshot(agentID: agentID) }
            catch { try service.requireOwner(); throw WorkspaceClientError.outcomeUnknown }
            baselines[agentID] = verified
            throw AgentRuntimeDefaultsPartialSaveError(committed: verified.defaults)
        }
    }

    /// A save changed what the catalog marks current: the cached copy and the read in flight are retired.
    func invalidateProviderCache(agentID: String) {
        providerLoads[agentID]?.task.cancel()
        providerLoads[agentID] = nil
        providerCache[agentID] = nil
        providerCacheFetchedAt[agentID] = nil
    }

    private func readSnapshot(agentID: String) async throws -> Snapshot {
        _ = try DirectHermesAgentProfileService.profileIdentifier(agentID)
        if let workspace = service.workspace as? DirectHermesWorkspaceClient, workspace.usesOpenClaw {
            try service.requireCapability(.modelsRead, profileID: agentID)
            guard let gateway = workspace.gatewayAdministration(profile: agentID) else {
                throw WorkspaceClientError.ownerChanged
            }
            if gateway.capabilities.contains(.configEdit) {
                let state = try await gateway.settings()
                try service.requireOwner()
                return Self.gatewaySnapshot(state, socket: gateway.gateway.connectID)
            }
        }
        let described = try await service.request(.profilesDescribe, ["name": .string(agentID)],
                                                  capability: .modelsRead, profileID: agentID)
        guard described["name"]?.string == agentID, let model = described["model"]?.object,
              let provider = model["provider"]?.string, let modelID = model["default"]?.string else {
            throw WorkspaceClientError.invalidResponse
        }
        let payload = try await service.request(.agentDefaultsGet, ["profile": .string(agentID)],
                                                capability: .modelsRead, profileID: agentID)
        let agent = try DirectHermesAgentProfileService.object(payload["agent"])
        let delegation = try DirectHermesAgentProfileService.object(payload["delegation"])
        let cron = try DirectHermesAgentProfileService.object(payload["cron"])
        guard let hasEndpointOverride = delegation["has_base_url_override"]?.boolean else {
            throw WorkspaceClientError.invalidResponse
        }
        var support = AgentRuntimeDefaultsSupport()
        support.reasoningUnavailableReasons[.scheduledTasks] =
            "Scheduled tasks use their own reasoning override, or Hermes' main and per-model defaults."
        support.reasoningNotes[.mainChats] =
            "This is the global default. Hermes may apply a model-specific reasoning override."
        if hasEndpointOverride {
            support.modelUnavailableReasons[.subagents] =
                "Hermes uses a custom endpoint for subagents. Change that override on the computer before choosing a different provider here."
        }
        let defaults = AgentRuntimeDefaults(
            mainChats: AgentRuntimeSelection(providerID: provider, modelID: modelID,
                reasoningEffort: try Self.effort(agent["reasoning_effort"]),
                fastMode: FastMode(try Self.string(agent["service_tier"]))),
            subagents: AgentRuntimeSelection(
                providerID: try Self.string(delegation["provider"]), modelID: try Self.string(delegation["model"]),
                reasoningEffort: try Self.effort(delegation["reasoning_effort"])
            ),
            scheduledTasks: AgentRuntimeSelection(
                providerID: try Self.string(cron["model_provider"]), modelID: try Self.string(cron["model"]),
                reasoningEffort: ""
            )
        )
        for scope in AgentRuntimeScope.allCases {
            _ = try DirectHermesAgentProfileService.text(defaults[scope].providerID, maximumBytes: 128)
            _ = try DirectHermesAgentProfileService.text(defaults[scope].modelID, maximumBytes: 256)
        }
        return Snapshot(defaults: defaults, support: support)
    }

    private func validate(_ desired: AgentRuntimeDefaults, baseline: Snapshot,
                          providers: [BighelpLinkModelProvider]) throws {
        guard desired.scheduledTasks.reasoningEffort.isEmpty,
              desired.scheduledTasks.fastMode == baseline.defaults.scheduledTasks.fastMode,
              desired.subagents.fastMode == baseline.defaults.subagents.fastMode else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        if desired.mainChats.fastMode != baseline.defaults.mainChats.fastMode {
            guard desired.mainChats.fastMode == .on || desired.mainChats.fastMode == .off else {
                throw WorkspaceClientError.invalidRequest
            }
            // Turning it off is always safe, including a default left behind
            // after switching to an unsupported model on another client.
            if desired.mainChats.fastMode == .on {
                guard FastMode.unavailableReason(provider: providers.first { $0.id == desired.mainChats.providerID },
                                                 model: desired.mainChats.modelID) == nil else {
                    throw WorkspaceClientError.unavailable(.unsupportedOperation)
                }
            }
        }
        for scope in AgentRuntimeScope.allCases {
            let new = desired[scope], old = baseline.defaults[scope]
            if new.providerID != old.providerID || new.modelID != old.modelID {
                guard baseline.support.modelUnavailableReasons[scope] == nil else {
                    throw WorkspaceClientError.unavailable(.policyRestricted)
                }
                if scope == .mainChats || !new.providerID.isEmpty || !new.modelID.isEmpty {
                    guard providers.contains(where: {
                        $0.id == new.providerID && $0.models.contains(new.modelID)
                    }) else { throw WorkspaceClientError.invalidRequest }
                }
            }
            if new.reasoningEffort != old.reasoningEffort,
               !AgentReasoningOption.all.contains(where: { $0.value == new.reasoningEffort }) {
                throw WorkspaceClientError.invalidRequest
            }
        }
    }

    private static func childChanges(_ desired: AgentRuntimeDefaults, old: AgentRuntimeDefaults) -> [String: BighelpJSONValue] {
        var config: [String: BighelpJSONValue] = [:]
        var delegation: [String: BighelpJSONValue] = [:]
        if desired.subagents.providerID != old.subagents.providerID { delegation["provider"] = .string(desired.subagents.providerID) }
        if desired.subagents.modelID != old.subagents.modelID { delegation["model"] = .string(desired.subagents.modelID) }
        if desired.subagents.reasoningEffort != old.subagents.reasoningEffort {
            delegation["reasoning_effort"] = desired.subagents.reasoningEffort == "none" ? .boolean(false) : .string(desired.subagents.reasoningEffort)
        }
        if !delegation.isEmpty { config["delegation"] = .object(delegation) }
        var cron: [String: BighelpJSONValue] = [:]
        if desired.scheduledTasks.providerID != old.scheduledTasks.providerID { cron["model_provider"] = .string(desired.scheduledTasks.providerID) }
        if desired.scheduledTasks.modelID != old.scheduledTasks.modelID { cron["model"] = .string(desired.scheduledTasks.modelID) }
        if !cron.isEmpty { config["cron"] = .object(cron) }
        return config
    }

    private static func string(_ value: BighelpJSONValue?) throws -> String {
        try DirectHermesAgentProfileService.optionalText(value, maximumBytes: 256) ?? ""
    }

    private static func effort(_ value: BighelpJSONValue?) throws -> String {
        if value == .boolean(false) { return "none" }
        if value == .boolean(true) { return "" }
        let raw = try DirectHermesAgentProfileService.optionalText(value, maximumBytes: 64) ?? ""
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["none", "false", "disabled"].contains(normalized) { return "none" }
        guard normalized.isEmpty || AgentReasoningOption.all.contains(where: { $0.value == normalized }) else {
            throw WorkspaceClientError.invalidResponse
        }
        return normalized
    }
}

// OpenClaw exposes agent runtime defaults through versioned configuration.
// Preserve the native editor's confirmation and ownership checks for these saves.
extension DirectHermesAgentRuntimeDefaultsClient {
    private static func gatewaySnapshot(_ state: OpenClawAdministration.Settings, socket: String) -> Snapshot {
        let runtime = state.runtime
        func selection(_ model: String?, _ thinking: String?) -> AgentRuntimeSelection {
            let pair = OpenClawWorkspace.splitModel(model)
            return AgentRuntimeSelection(providerID: pair.provider, modelID: pair.id,
                reasoningEffort: thinking == "off" ? "none" : thinking ?? "")
        }
        var defaults = AgentRuntimeDefaults.automatic
        defaults.mainChats = selection(runtime.model, runtime.thinking)
        defaults.mainChats.fastMode = FastMode(runtime.speed)
        defaults.subagents = selection(runtime.childModel, runtime.childThinking)
        var support = AgentRuntimeDefaultsSupport()
        let scheduled = "Choose a model and thinking level on each OpenClaw scheduled task."
        support.modelUnavailableReasons[.scheduledTasks] = scheduled
        support.reasoningUnavailableReasons[.scheduledTasks] = scheduled
        support.reasoningNotes[.mainChats] = "Applies to this bot on the selected OpenClaw Gateway."
        return Snapshot(defaults: defaults, support: support, gateway: state, socket: socket)
    }

    private func saveGateway(_ desired: AgentRuntimeDefaults, baseline: Snapshot,
                             settings: OpenClawAdministration.Settings, agentID: String, confirmed: Bool) async throws {
        guard desired != baseline.defaults else { return }
        guard let workspace = service.workspace as? DirectHermesWorkspaceClient,
              let editor = workspace.gatewayAdministration(profile: agentID),
              editor.gateway.connectID == baseline.socket else { throw WorkspaceClientError.ownerChanged }
        func model(_ selection: AgentRuntimeSelection) throws -> String? {
            guard !selection.modelID.isEmpty else { return nil }
            guard !selection.providerID.contains("/") else { throw WorkspaceClientError.invalidRequest }
            return selection.providerID.isEmpty ? selection.modelID : selection.providerID + "/" + selection.modelID
        }
        func thinking(_ level: String) -> String? {
            level.isEmpty ? nil : level == "none" ? "off" : level
        }
        var next = settings.runtime
        next.model = try model(desired.mainChats)
        next.childModel = try model(desired.subagents)
        next.thinking = thinking(desired.mainChats.reasoningEffort)
        next.childThinking = thinking(desired.subagents.reasoningEffort)
        next.speed = desired.mainChats.fastMode.value
        if !confirmed, next.model != settings.runtime.model || next.childModel != settings.runtime.childModel {
            let token = AgentRuntimeDefaultsSaveConfirmation(id: UUID(), agentID: agentID, defaults: desired,
                message: "Change this bot’s OpenClaw model defaults? New chats or delegated runs may incur provider charges.")
            confirmation = token
            confirmationExpiresAt = Date.now.addingTimeInterval(300)
            throw AgentRuntimeDefaultsConfirmationRequired(confirmation: token)
        }
        try await editor.changeRuntime(next, from: settings)
        invalidateProviderCache(agentID: agentID)
        guard let verified = try? await readSnapshot(agentID: agentID), verified.socket == baseline.socket else {
            throw WorkspaceClientError.outcomeUnknown
        }
        baselines[agentID] = verified
        guard verified.defaults == desired else { throw AgentRuntimeDefaultsPartialSaveError(committed: verified.defaults) }
    }
}
