import SwiftUI
import UIKit

// Same RootShellView owner; no new model, lifecycle or navigation state.
extension RootShellView {
    @ViewBuilder
    func nativeCapabilitiesDestination(_ kind: CapabilitiesManagementKind, destination: WorkspaceDestination) -> some View {
        let presentation = capabilitiesPresentations[destination]
        switch presentation.map({ availability(of: $0.owner, profileID: $0.profileID, current: currentWorkspaceOwner,
                                               signIn: workspaceSignIn) }) ?? .unavailable {
        case .current:
            if let presentation {
                CapabilitiesManagementView(kind: kind, hostName: workspaceHostName,
                    profileName: workspaceProfileName, dependencies: presentation.dependencies)
                    .id(presentation.id)
                    .toolbar {
                        if kind == .skills && workspaceConnections?.hosts.selectedHost?.isOpenClaw != true {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Edit Skills") { appState.open(.skillsAndTools) }
                            }
                        }
                    }
            }
        case .reconnecting:
            WorkspaceReconnectingView(destination: destination, hostName: workspaceHostName,
                                      hasFailed: connectionKeeper.state == .disconnected)
        case .unavailable:
            WorkspaceUnavailableView(destination: destination, hostName: workspaceHostName,
                reason: "Open this feature again after connecting to the selected computer and profile.")
        }
    }

    /// Default model, Provider Keys and the other host pages. Leaving the app
    /// reconnects; the page waits for the connection instead of asking to be
    /// opened again (`WorkspaceScreenAvailability`).
    @ViewBuilder
    func hostAdministrationDestination(_ destination: WorkspaceDestination) -> some View {
        let presentation = administrationPresentations[destination]
        switch presentation.map({ availability(of: $0.owner, profileID: $0.profileID, current: administrationOwner,
                                               signIn: administrationSignIn) }) ?? .unavailable {
        case .current:
            if let presentation {
                NativeAdministrationDestination(presentation: presentation,
                    permissionCenter: permissionCenter, agents: modelAdministrationAgents,
                    reasoningDefaults: agentRuntimeDefaults, demoProviderAccounts: demoProviderKeysStore)
            }
        case .reconnecting:
            WorkspaceReconnectingView(destination: destination, hostName: workspaceHostName,
                                      hasFailed: connectionKeeper.state == .disconnected)
        case .unavailable:
            WorkspaceUnavailableView(destination: destination, hostName: workspaceHostName,
                reason: "Reopen this feature after connecting to the selected computer and profile.")
        }
    }

    /// A page opened for another agent is not this one's.
    private func availability(of owner: WorkspaceOwner, profileID: String, current: WorkspaceOwner?,
                              signIn: WorkspaceSignIn?) -> WorkspaceScreenAvailability {
        guard Data(profileID.utf8) == Data(workspaceAgentID.utf8) else { return .unavailable }
        return .of(openedFor: owner, current: current, signIn: signIn)
    }

    /// The workspace pages in the navigation stack, bottom first.
    var openWorkspaceDestinations: [WorkspaceDestination] {
        appState.path.compactMap { route in
            if case .workspaceManagement(let destination) = route { return destination }
            return nil
        }
    }

    /// Pages that left the stack let go of their connection; the ones still
    /// in it (under Provider Keys, say) keep theirs.
    func retireClosedWorkspacePresentations() {
        let open = Set(openWorkspaceDestinations)
        for page in administrationPresentations.keep(only: open) { page.retire() }
        _ = capabilitiesPresentations.keep(only: open)
        if open.isDisjoint(with: [.sessionMaintenance, .profileLifecycle]), lifecycleCoordinator != nil {
            lifecycleCoordinator = nil
            lifecycleProfileID = nil
            lifecyclePresentationID = nil
        }
    }

    func openWorkspaceDestination(_ destination: WorkspaceDestination) {
        _ = presentWorkspaceDestination(destination, reattaching: false)
    }

    /// After a reconnect to the same computer, every host page in the stack gets
    /// the new connection in place, not just the one on top (Default model under
    /// Provider Keys), instead of asking to be opened again.
    /// False: the host isn't all the way back yet, so try again later.
    func reattachWorkspacePresentations() -> Bool {
        let open = openWorkspaceDestinations
        guard !open.isEmpty else { return true }
        var reattached = true
        for destination in Set(open) where opensHostAdministration(destination)
            || (CapabilitiesManagementKind(destination: destination).map(opensNativeCapabilities) ?? false) {
            let owner = administrationPresentations[destination]?.owner ?? capabilitiesPresentations[destination]?.owner
            if let owner, owner == administrationOwner || owner == currentWorkspaceOwner { continue }
            reattached = presentWorkspaceDestination(destination, reattaching: true) && reattached
        }
        if lifecycleCoordinator != nil,
           let destination = open.last(where: { $0 == .sessionMaintenance || $0 == .profileLifecycle }) {
            reattached = openLifecycleDestination(destination, reattaching: true) && reattached
        }
        // Of the rest, only the management list keeps a connection of its own.
        if managementStore != nil {
            if let store = makeWorkspaceManagementStore() {
                managementStore?.retire()
                managementStore = store
            } else {
                reattached = false
            }
        }
        return reattached
    }

    /// Opens a workspace screen, or (`reattaching`) gives the one already open
    /// a new connection, quietly and without navigating.
    private func presentWorkspaceDestination(_ destination: WorkspaceDestination, reattaching: Bool) -> Bool {
        if destination == .sessionMaintenance || destination == .profileLifecycle {
            return openLifecycleDestination(destination, reattaching: reattaching)
        }
        if opensHostAdministration(destination) {
            var presentation: NativeAdministrationPresentation?
            if usesWorkspaceFixtures {
                presentation = makeDemoAdministrationPresentation(destination)
                if presentation == nil, reattaching { return false }
            } else if let owner = currentWorkspaceOwner,
               let connections = workspaceConnections,
               let direct = connections.hosts.selectedWorkspace?.nativeClient,
               let invalidationSource = connections.nativeInvalidationSource(authority: owner.authority) {
                let profileID = workspaceAgentID
                let servingProfileID = connections.workspace?.nativeContext?.servingProfileID
                guard invalidationSource.owner == owner,
                      invalidationSource.servingProfileID.map({ Data($0.utf8) })
                        == servingProfileID.map({ Data($0.utf8) }) else {
                    if !reattaching {
                        actionErrorMessage = String(localized: "Management updates could not be connected. Reopen this feature after refreshing the selected computer.")
                    }
                    return false
                }
                let stockGit: NativeStockGitProjectPresentation?
                if destination == .projects, let runtime = nativeRuntime {
                    do { stockGit = try runtime.stockGitPresentation(profileID: profileID) }
                    catch {
                        if !reattaching {
                            actionErrorMessage = String(localized: "Project changes could not be connected. Reopen Projects after refreshing this computer.")
                        }
                        return false
                    }
                } else {
                    stockGit = nil
                }
                presentation = NativeAdministrationPresentation(
                    destination: destination, hostName: workspaceHostName, profileID: profileID,
                    servingProfileID: servingProfileID,
                    rpc: direct, http: direct, owner: owner, currentOwner: {
                        guard Data(workspaceAgentID.utf8) == Data(profileID.utf8) else { return nil }
                        return currentWorkspaceOwner
                    }, connections: connections, invalidationSource: invalidationSource, stockGit: stockGit)
            } else if reattaching {
                return false
            }
            // Opening one page leaves the ones under it alone.
            if let presentation { administrationPresentations.open(presentation, for: destination)?.retire() }
            if !reattaching { appState.open(.workspaceManagement(destination)) }
            return true
        }
        if let kind = CapabilitiesManagementKind(destination: destination), opensNativeCapabilities(kind) {
            var presentation: NativeCapabilitiesPresentation?
            if usesDemoCapabilityCatalogs {
                presentation = makeDemoCapabilitiesPresentation(kind)
            } else if let owner = currentWorkspaceOwner,
               let direct = workspaceConnections?.hosts.selectedWorkspace?.nativeClient {
                let profileID = workspaceAgentID
                let current: @MainActor () -> WorkspaceOwner? = {
                    guard workspaceAgentID == profileID else { return nil }
                    return currentWorkspaceOwner
                }
                let actionStatusClient = DirectHermesHostOperationsClient(rpc: direct, http: direct,
                    owner: owner, currentOwner: current)
                presentation = NativeCapabilitiesPresentation(
                    kind: kind, owner: owner, profileID: profileID,
                    dependencies: CapabilitiesManagementDependencies(
                        skills: DirectHermesSkillsHubClient(http: direct, owner: owner, profileID: profileID, currentOwner: current, actionStatusClient: actionStatusClient),
                        mcp: DirectHermesMCPClient(http: direct, rpc: direct, owner: owner, profileID: profileID, currentOwner: current, actionStatusClient: actionStatusClient),
                        plugins: DirectHermesPluginLifecycleClient(
                            http: direct, owner: owner, currentOwner: current,
                            marketplace: DirectHermesPluginMarketplaceClient { [weak workspaceConnections] in
                                workspaceConnections?.workspace
                            }),
                        toolsets: DirectHermesToolsetClient(http: direct, owner: owner, profileID: profileID, currentOwner: current, actionStatusClient: actionStatusClient),
                        reconnectCatalog: {
                            guard workspaceAgentID == profileID, let selected = currentWorkspaceOwner,
                                  selected.signIn == owner.signIn,
                                  let client = workspaceConnections?.hosts.selectedWorkspace?.nativeClient else { return nil }
                            return client.gatewayAdministration(profile: profileID) {
                                workspaceAgentID == profileID && currentWorkspaceOwner == selected
                            }
                        }
                    )
                )
            } else if reattaching {
                return false
            }
            if let presentation { capabilitiesPresentations.open(presentation, for: destination) }
            if !reattaching { appState.open(.workspaceManagement(destination)) }
            return true
        }
        if reattaching { return true }
        switch destination {
        case .scheduledTasks:
            openScheduledTasks(filteredTo: nil)
        case .logs:
            managementStore?.retire()
            managementStore = nil
            appState.open(.workspaceManagement(.logs))
        case .wiki:
            managementStore?.retire()
            managementStore = nil
            appState.open(.workspaceManagement(.wiki))
        case .skills:
            appState.open(.skillsAndTools)
        case .profiles:
            guard let owner = currentWorkspaceOwner,
                  let profile = agents.resolvedAgent(explicitID: nil),
                  currentWorkspaceCapabilities.supports(.profilesEdit, owner: owner, profileID: profile.id) else {
                actionErrorMessage = String(localized: "Connect to this computer before editing its bot.")
                return false
            }
            // Every door to a bot opens its page.
            appState.open(.simpleBotProfile(agentID: profile.id))
        case .instances:
            appState.open(.workspaceConnections)
        case .voice, .permissions:
            managementStore?.retire()
            managementStore = nil
            appState.open(.workspaceManagement(destination))
        default:
            managementStore?.retire()
            managementStore = makeWorkspaceManagementStore()
            appState.open(.workspaceManagement(destination))
        }
        return true
    }

    /// Demo runs open Plugins and the Skills Hub on made-up catalogs (`DemoCapabilityCatalogHost`);
    /// MCP and Toolsets keep the fixture list.
    var usesDemoCapabilityCatalogs: Bool {
        #if DEBUG
        return usesWorkspaceFixtures && workspaceConnections?.isDirectSelected != true
        #else
        return false
        #endif
    }

    /// Whether `kind` opens its native management screen rather than the fixture list.
    func opensNativeCapabilities(_ kind: CapabilitiesManagementKind) -> Bool {
        !usesWorkspaceFixtures || (usesDemoCapabilityCatalogs && (kind == .skills || kind == .plugins))
    }

    /// Demo runs: the real Skills Hub and Plugins clients against the made-up host.
    private func makeDemoCapabilitiesPresentation(_ kind: CapabilitiesManagementKind) -> NativeCapabilitiesPresentation? {
        #if DEBUG
        guard let owner = currentWorkspaceOwner else { return nil }
        let profileID = workspaceAgentID
        let current: @MainActor () -> WorkspaceOwner? = {
            guard workspaceAgentID == profileID else { return nil }
            return currentWorkspaceOwner
        }
        let host = DemoCapabilityCatalogHost.shared
        return NativeCapabilitiesPresentation(
            kind: kind, owner: owner, profileID: profileID,
            dependencies: CapabilitiesManagementDependencies(
                skills: DirectHermesSkillsHubClient(http: host, owner: owner, profileID: profileID, currentOwner: current),
                mcp: DirectHermesMCPClient(http: host, owner: owner, profileID: profileID, currentOwner: current),
                plugins: DirectHermesPluginLifecycleClient(http: host, owner: owner, currentOwner: current,
                                                           marketplace: DemoPluginMarketplace()),
                toolsets: DirectHermesToolsetClient(http: host, owner: owner, profileID: profileID, currentOwner: current)))
        #else
        return nil
        #endif
    }

    /// Demo runs: the same host page on made-up data (`DemoModels`).
    private func makeDemoAdministrationPresentation(_ destination: WorkspaceDestination) -> NativeAdministrationPresentation? {
        #if DEBUG
        guard let owner = administrationOwner else { return nil }
        let profileID = workspaceAgentID
        let transport = DemoModels.transport
        return NativeAdministrationPresentation(
            destination: destination, hostName: workspaceHostName, profileID: profileID,
            servingProfileID: profileID, rpc: transport, http: transport, owner: owner, currentOwner: {
                guard Data(workspaceAgentID.utf8) == Data(profileID.utf8) else { return nil }
                return administrationOwner
            }, connections: nil, invalidationSource: nil)
        #else
        return nil
        #endif
    }

    private func makeWorkspaceManagementStore() -> WorkspaceManagementStore? {
        let profileID = workspaceAgentID
        if usesWorkspaceFixtures, let owner = currentWorkspaceOwner {
            return WorkspaceManagementStore(
                hostName: workspaceHostName, profileName: workspaceProfileName,
                client: FixtureWorkspaceManagementClient(),
                isCurrent: { currentWorkspaceOwner == owner && workspaceAgentID == profileID }
            )
        } else if let owner = currentWorkspaceOwner, let performer = workspaceConnections?.workspace {
            return WorkspaceManagementStore(
                hostName: workspaceHostName, profileName: workspaceProfileName,
                client: NativeWorkspaceManagementClient(
                    owner: owner, profileID: profileID, performer: performer,
                    isCurrent: { currentWorkspaceOwner == owner && workspaceAgentID == profileID }
                ),
                isCurrent: { currentWorkspaceOwner == owner && workspaceAgentID == profileID }
            )
        }
        return nil
    }

    /// Deleting from a bot's page. Same lifecycle path as Profiles, with no navigation beyond leaving a
    /// chat that was retired.
    var agentDeletionAction: AgentDeletionAction? {
        if usesWorkspaceFixtures, nativeRuntime == nil {
            // The demo has no computer: the agent leaves its own list, and its screens close the same way.
            return AgentDeletionAction { profileID in
                guard try await agents.deleteFromOwnList(profileID: profileID) else {
                    throw WorkspaceClientError.unavailable(.notConnected)
                }
                closeScreens(ofDeletedAgent: profileID, chats: [])
            }
        }
        guard nativeRuntime != nil, let workspaceConnections, let owner = currentWorkspaceOwner else { return nil }
        let openClaw = owner.isOpenClaw || workspaceConnections.hosts.selectedHost?.isOpenClaw == true
        if openClaw {
            guard workspaceConnections.hosts.selectedWorkspace?.nativeClient?.openClaw?.workspace.canRemoveAgents == true
            else { return nil }
        }
        return AgentDeletionAction(keepsHostData: openClaw) { profileID in try await deleteAgentProfile(profileID) }
    }

    /// Deletes the agent on the computer, then takes the person back to where they were before
    /// its screens: its editor closes, and its profile and chats leave the navigation (#949).
    func deleteAgentProfile(_ profileID: String) async throws {
        guard let connections = workspaceConnections, let owner = currentWorkspaceOwner,
              connections.owner == owner, let runtime = nativeRuntime else {
            throw WorkspaceClientError.unavailable(.notConnected)
        }
        let retired = AgentDeletionRetiredChats()
        let coordinator = try NativeWorkspaceLifecycleCoordinator(
            owner: owner, connections: connections, catalog: sessionCatalog, agents: agents, bridge: runtime.bridge,
            adoptedSession: { _ in throw CancellationError() },
            retiredProfile: { _, retiredSessionIDs in
                guard currentWorkspaceOwner == owner else { throw WorkspaceClientError.ownerChanged }
                retired.ids.formUnion(retiredSessionIDs)
                if let active = appState.activeConversationID, retiredSessionIDs.contains(active) {
                    sessionRestoreTask?.cancel()
                    sessionRestoreTask = nil
                    sessionRestoreRequest = nil
                    appState.resetForHostBoundary()
                }
            },
            reconciledProfile: { _ in
                guard currentWorkspaceOwner == owner else { throw WorkspaceClientError.ownerChanged }
                guard await runtime.refreshLocalCache() else { throw NativeWorkspaceLifecycleError.sharedStateMismatch }
            },
            reconciledClosedRuntime: { visibleID, _ in
                guard currentWorkspaceOwner == owner else { throw WorkspaceClientError.ownerChanged }
                if appState.activeConversationID == visibleID {
                    sessionRestoreTask?.cancel()
                    sessionRestoreTask = nil
                    sessionRestoreRequest = nil
                    appState.select(.chats)
                }
            })
        do {
            try await coordinator.deleteAgent(profileID: profileID)
        } catch let error where AgentDeletionRecovery.leavesOutcomeOpen(error) {
            // Hermes takes up to ten seconds to stop an agent before it removes it, and the
            // connection can change in that time. The agent list there is now says what happened.
            let signIn = owner.signIn
            let deleted = await AgentDeletionRecovery.confirmsDeleted(.init(
                isSameComputer: { currentWorkspaceOwner?.signIn == signIn },
                isReady: { nativeRuntime.map { $0.isReady && !$0.isSuspended && !$0.isRefreshing } ?? false },
                reloadAgents: { try await agents.reloadAfterProfileLifecycleChange() },
                hasAgent: { agents.profiles.contains { $0.id.utf8.elementsEqual(profileID.utf8) } }))
            guard deleted else { throw error }
            agents.removeProfilePreferences(profileID: profileID)
            nativeRuntime?.bridge.invalidateCatalogAfterProfileChange()
        }
        closeScreens(ofDeletedAgent: profileID, chats: retired.ids)
    }

    /// The deleted bot's page and chats leave the screen, so the person lands where they were before
    /// them instead of on a page for a bot that isn't there.
    func closeScreens(ofDeletedAgent profileID: String, chats: Set<String>) {
        appState.path.removeAll { route in
            switch route {
            case .simpleBotProfile(let agentID, _): agentID == profileID
            case .chat(let conversationID): chats.contains(conversationID)
            default: false
            }
        }
    }

    /// `profileID`: Manage bots from a bot's page opens on that bot; else the bot in use.
    func openLifecycleDestination(_ destination: WorkspaceDestination, reattaching: Bool,
                                  profileID: String? = nil) -> Bool {
        let presentationID = UUID()
        do {
            guard let coordinator = try makeLifecycleCoordinator(isShown: { lifecyclePresentationID == presentationID })
            else {
                if !reattaching {
                    actionErrorMessage = String(localized: "Connect to a native Hermes computer before managing chats or profiles.")
                }
                return false
            }
            lifecycleCoordinator = coordinator
            lifecycleProfileID = profileID ?? (reattaching ? (lifecycleProfileID ?? workspaceAgentID) : workspaceAgentID)
            lifecyclePresentationID = presentationID
            if !reattaching { appState.open(.workspaceManagement(destination)) }
            return true
        } catch {
            if !reattaching {
                actionErrorMessage = String(localized: "The chat and profile controls could not connect to this computer.")
            }
            return false
        }
    }

    /// Manage Sessions' and Manage Profiles' connection to the computer in use; nil without one.
    /// `isShown` says whether the page that asked still shows: only then may an import open its
    /// chat, or a rename or delete go back to the chats.
    func makeLifecycleCoordinator(isShown: @escaping @MainActor () -> Bool) throws -> NativeWorkspaceLifecycleCoordinator? {
        guard let connections = workspaceConnections, let owner = currentWorkspaceOwner,
              connections.owner == owner, let runtime = nativeRuntime else { return nil }
        // Renaming an agent refuses while one of its chats has a draft; drafts typed since a chat
        // last saved (`ChatDraftJournal`) reach the chat first.
        featureStore.flushChatPersistence()
        return try NativeWorkspaceLifecycleCoordinator(
            owner: owner, connections: connections, catalog: sessionCatalog, agents: agents, bridge: runtime.bridge,
            adoptedSession: { summary in
                guard currentWorkspaceOwner == owner, isShown() else { throw CancellationError() }
                openSession(summary)
            },
            retiredProfile: { _, retiredSessionIDs in
                guard currentWorkspaceOwner == owner else { throw WorkspaceClientError.ownerChanged }
                if let active = appState.activeConversationID, retiredSessionIDs.contains(active) {
                    sessionRestoreTask?.cancel()
                    sessionRestoreTask = nil
                    sessionRestoreRequest = nil
                    appState.resetForHostBoundary()
                }
            },
            reconciledProfile: { result in
                guard currentWorkspaceOwner == owner else { throw WorkspaceClientError.ownerChanged }
                guard await runtime.refreshLocalCache() else { throw NativeWorkspaceLifecycleError.sharedStateMismatch }
                guard currentWorkspaceOwner == owner else { throw WorkspaceClientError.ownerChanged }
                if isShown() {
                    switch result.change {
                    case .renamed, .deleted: appState.select(.conversations)
                    default: break
                    }
                }
            },
            reconciledClosedRuntime: { visibleID, _ in
                guard currentWorkspaceOwner == owner, isShown() else { throw WorkspaceClientError.ownerChanged }
                if appState.activeConversationID == visibleID {
                    sessionRestoreTask?.cancel()
                    sessionRestoreTask = nil
                    sessionRestoreRequest = nil
                    appState.select(.chats)
                }
            })
    }

    func handleAgentWorkspaceAction(_ request: AgentWorkspaceActionRequest) {
        guard currentWorkspaceOwner == request.owner else {
            actionErrorMessage = WorkspaceClientError.ownerChanged.localizedDescription
            return
        }
        switch request.action {
        case .openGroup(let id):
            openHostedGroup(id, owner: request.owner, settings: false)
        case .openGroupSettings(let id):
            openHostedGroup(id, owner: request.owner, settings: true)
        case .renameGroup(let id, let name):
            Task { @MainActor in
                guard currentWorkspaceOwner == request.owner else { return }
                do {
                    _ = try await botModeRooms.openNativeRoom(roomID: id)
                    guard currentWorkspaceOwner == request.owner else { return }
                    try await botModeRooms.renameNativeRoom(roomID: id, name: name)
                } catch {
                    guard currentWorkspaceOwner == request.owner else { return }
                    actionErrorMessage = String(localized: "The group could not be renamed. Check the computer and try again.")
                }
            }
        case .deleteGroup(let id):
            Task { @MainActor in
                guard currentWorkspaceOwner == request.owner else { return }
                do {
                    try await botModeRooms.deleteNativeRoom(roomID: id)
                    guard currentWorkspaceOwner == request.owner else { return }
                    sessionCatalog.removeConfirmedHostedGroup(roomID: id)
                }
                catch {
                    guard currentWorkspaceOwner == request.owner else { return }
                    actionErrorMessage = String(localized: "The group deletion was not confirmed. Refresh before trying again.")
                }
            }
        case .createGroup(let seed):
            guard botModeRooms.offersNewGroupChat else {
                actionErrorMessage = WorkspaceUnavailableReason.driverUnavailable.message
                return
            }
            groupCreationSeed = seed
            groupCreationOwner = request.owner
            isGroupCreationPresented = true
        }
    }

    /// `firstMessage`: New chat's text for a group chat it just made, sent there once it opens.
    /// `opened` is called once: with the chat's ID when it is on screen, else nil.
    func openHostedGroup(_ id: String, owner: WorkspaceOwner, settings: Bool, firstMessage: String? = nil,
                         opened: (@MainActor (String?) -> Void)? = nil) {
        Task { @MainActor in
            guard currentWorkspaceOwner == owner else {
                opened?(nil)
                return
            }
            do {
                let room = try await botModeRooms.openNativeRoom(roomID: id)
                guard currentWorkspaceOwner == owner else { throw WorkspaceClientError.ownerChanged }
                let record = try sessionCatalog.installWorkspaceRecord(
                    SessionRecord(id: "hermes-room:\(room.id)", kind: .botMode, agentIDs: room.profileIDs,
                                  title: room.title, remoteSource: "hermes-room", botModeRoomID: room.id),
                    ownerIsCurrent: { currentWorkspaceOwner == owner }
                )
                let sendsFirstMessage = firstMessage?.isEmpty == false
                if let firstMessage, sendsFirstMessage { sessionCatalog.updateDraft(firstMessage, for: record.id) }
                let route = AppRoute.chat(conversationID: record.id)
                guard featureStore.prepare(route),
                      case .chat(let model)? = featureStore.preparedModel(for: route) else {
                    throw WorkspaceClientError.unavailable(.unsupportedOperation)
                }
                // Only once the chat can show: a group chat that didn't open keeps the text in its
                // box, and must not send it by itself when the person opens it later.
                if sendsFirstMessage { appState.sendsDraftOnOpen.insert(record.id) }
                if settings {
                    appState.open(.groupSettings(roomID: room.id, conversationID: model.conversationID))
                    opened?(nil)
                } else {
                    appState.activateConversation(id: record.id, source: .sessions)
                    // New chat's own paths take its blank chat off the stack here (`dropNewChatBlank`).
                    // A group chat opened any other way (a link, an alert, Chats) leaves the stack as it is.
                    opened?(record.id)
                }
            } catch {
                opened?(nil)
                guard currentWorkspaceOwner == owner else { return }
                // Hermes' own sentence stays as Hermes wrote it.
                actionErrorMessage = HermesRefusalMessage.sentence(in: error)
                    .map { String(localized: "Hermes could not open this group. \($0)") }
                    ?? String(localized: "Hermes could not open this group. Check the computer and try again.")
            }
        }
    }

}
