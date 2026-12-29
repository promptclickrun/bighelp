import SwiftUI

// The Bots view of the first tab, the bot page, and the loader that covers a chat while it opens.
extension RootShellView {
    /// Every computer shown: a bot on another gateway opens once that gateway is connected and its chats
    /// are loaded, often a few seconds. The lifter loader covers the whole wait, from the tap to
    /// the chat, so the screen never looks stuck; Cancel goes back to where the tap came from.
    @ViewBuilder var simpleBotsOpeningLoader: some View {
        #if DEBUG
        // Demo hosts can't be switched to; this shows the loader for screenshots.
        if ProcessInfo.processInfo.arguments.contains("-test-simple-bots-opening") {
            SimpleBotsOpeningOverlay(botName: "Mina Shah", gatewayName: "Studio Mac", onCancel: {})
        }
        #endif
        if showsEveryHost, let fleet, let pending = fleet.pendingOpen {
            SimpleBotsOpeningOverlay(
                botName: pending.profileID.flatMap { fleet.agent(hostID: pending.hostID, profileID: $0)?.name },
                gatewayName: fleet.hostName(pending.hostID),
                onCancel: cancelPendingFleetOpen)
            .transition(.opacity)
        } else {
            SimpleBotsChatOpeningLayer(opening: simpleBotsChatOpening,
                                       readiness: { simpleBotsChatOpeningReadiness },
                                       onCancel: cancelSimpleBotsChatOpening)
        }
    }

    /// A chat opening from a list, a search, a bot page or a link.
    func beginSimpleBotsChatOpening(_ session: SessionSummary) -> UUID {
        let agentID = session.kind == .direct && session.agentIDs.count == 1 ? session.agentIDs[0] : nil
        let name = agentID.flatMap { id in agents.profiles.first { $0.id == id }?.name } ?? session.title
        return simpleBotsChatOpening.begin(agentID: agentID, name: name, originPath: appState.path,
                                           hasCachedContent: hasCachedChatContent(session.id))
    }

    func hasCachedChatContent(_ id: String) -> Bool {
        if let model = featureStore.preparedChatModel(id: id), !model.transcriptEntries.isEmpty { return true }
        guard let record = try? sessionCatalog.restoreSessionContent(id: id) else { return false }
        // A metadata row with accepted messages and no payload is not a cached empty chat.
        return !record.items.isEmpty || !record.activityEvents.isEmpty || !record.hasAcceptedMessage
    }

    /// After `openSession`: the chat is on screen (the loader waits for its messages if they aren't
    /// there yet), or nothing opened and the loader has nothing to wait for.
    func noteSimpleBotsChatOpened(_ opening: UUID, route: AppRoute) {
        guard case .chat(let id) = route, appState.path.last == route else {
            simpleBotsChatOpening.endIfNothingOpened(opening)
            return
        }
        simpleBotsChatOpening.attach(opening, conversationID: id)
        simpleBotsChatOpening.update(simpleBotsChatOpeningReadiness)
    }

    /// Ready once the chat on screen shows its messages: a saved copy, or the host's history once read.
    var simpleBotsChatOpeningReadiness: SimpleBotsChatOpening.Readiness {
        guard let opening = simpleBotsChatOpening.current else { return .waiting }
        if actionErrorMessage != nil { return .failed }
        guard let id = opening.conversationID else { return .waiting }
        // Moved on from it: nothing left to cover.
        guard appState.path.last == .chat(conversationID: id) else { return .failed }
        guard let model = featureStore.preparedChatModel(id: id) else { return .ready }
        return model.isHydratingHistory && model.transcriptEntries.isEmpty ? .waiting : .ready
    }

    /// Cancel on the opening loader: stop the lookup and go back to where the tap came from.
    func cancelSimpleBotsChatOpening() {
        guard let opening = simpleBotsChatOpening.cancel() else { return }
        canonicalChatCoordinator.cancel()
        guard opening.conversationID != nil, appState.path != opening.originPath else { return }
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { appState.path = opening.originPath }
    }

    var simpleBotsContext: SimpleBotsContext {
        let owner = currentWorkspaceOwner
        let capabilities = currentWorkspaceCapabilities
        func supports(_ capability: WorkspaceCapability) -> Bool {
            owner.map { capabilities.supports(capability, owner: $0, profileID: nil) } ?? false
        }
        return SimpleBotsContext(
            agents: agents, catalog: sessionCatalog,
            personName: userIdentity.identity.displayName, personImageURL: userIdentity.avatarURL(),
            scope: owner?.cacheScopeID ?? "local",
            canCreateBots: usesWorkspaceFixtures || supports(.profilesCreate),
            onOpenBot: { openAgentChat($0) },
            onOpenSession: { openSession($0) },
            onOpenSettings: { isUnifiedSettingsPresented = true },
            onOpenProfile: { appState.open(.simpleBotProfile(agentID: $0)) },
            onNewChat: { startNewChat(explicitAgentID: $0) },
            makeCreator: { makeSimpleBotCreator() },
            gateways: simpleBotsGateways,
            activity: botChatActivity,
            activitySource: botChatActivitySource,
            viewSwitch: homeViewSwitch,
            onToggleSidebar: HomeSidebarControlPolicy.showsInContent(
                on: .bots, sidebarAvailable: sidebarIsAvailable, isMac: BighelpPlatform.isMac,
                sidebarOpen: isHomeDrawerPresented
            ) ? { isHomeDrawerPresented.toggle() } : nil,
            fleet: fleet,
            onNewGroupChat: newGroupChatAction,
            onGroupSettings: { roomID in
                guard let owner else { return }
                handleAgentWorkspaceAction(.init(owner: owner, action: .openGroupSettings(roomID: roomID)))
            },
            onDeleteGroup: owner.flatMap { owner in
                botModeRooms.nativeCapabilities?.supports("groups.disband") == true ? { roomID in
                    handleAgentWorkspaceAction(.init(owner: owner, action: .deleteGroup(roomID: roomID)))
                } : nil
            },
            onOpenSection: { appState.open(.simpleBotsSection(id: $0)) },
            rooms: botModeRooms.catalogRooms,
            onOpenGroup: { roomID in
                guard let owner else { return }
                handleAgentWorkspaceAction(.init(owner: owner, action: .openGroup(roomID: roomID)))
            },
            chats: chatsInboxContext
        )
    }

    /// New Group Chat's Section row: the group chat goes in the picked section once it's made.
    var groupSectionChoice: BotModeCreateSectionChoice? {
        guard let fleet, let hostID = fleet.selectedHostID, !fleet.sections.isEmpty else { return nil }
        return BotModeCreateSectionChoice(sections: fleet.sections) { roomID, sectionID in
            fleet.file(groupKey: FleetID.make(hostID, "group/" + roomID), in: sectionID)
        }
    }

    /// Where the bots' working states come from: the gateway in use's plugin route, else what stock
    /// Hermes tells the app of its Bot Chats; with every computer shown, also the other gateways' fresh
    /// all-hosts copies. The closures hold only stores, so each tick reads what's current.
    var botChatActivitySource: BotChatActivitySource {
        let agents = agents, catalog = sessionCatalog, connections = workspaceConnections
        let fleet = fleet, settings = settings
        let fixtures = usesWorkspaceFixtures
        return BotChatActivitySource(
            live: {
                // Hidden bots last, so the ones shown are always in the request.
                let ids = (agents.profiles.filter { $0.placement?.isHidden != true }
                    + agents.profiles.filter { $0.placement?.isHidden == true }).map(\.id)
                if fixtures, connections?.isDirectSelected != true {
                    #if DEBUG
                    if DemoBotChatActivity.isOn {
                        return .init(scope: "fixtures", signIn: nil, agentIDs: ids, reader: DemoBotChatActivity(),
                                     fallback: { [:] })
                    }
                    #endif
                    return nil
                }
                guard let connections, let owner = connections.owner, let workspace = connections.workspace else {
                    return nil
                }
                let routed = workspace.readsBotChatActivity
                return .init(scope: owner.cacheScopeID, signIn: owner.signIn, agentIDs: ids,
                             reader: routed ? DirectHermesBotChatActivityClient(
                                 currentWorkspace: { [weak connections] in connections?.workspace }) : nil,
                             fallback: { BotChatActivitySignals.botChats(catalog.records) })
            },
            others: {
                guard settings.showsEveryComputer, let fleet else { return [:] }
                return BotChatActivitySignals.fleet(fleet.snapshots, now: Date())
            },
            refreshOthers: {
                guard settings.showsEveryComputer else { return }
                fleet?.refresh()
            })
    }

    /// Show every computer: every computer's bots. The one in use is live, or its all-hosts copy until its agents
    /// are known (the home stays on screen while it connects); the others come from their copies, which
    /// stay current because those gateways stay connected (`keepsFleetHostsConnected`).
    var simpleBotsGateways: SimpleBotsGateways? {
        guard showsEveryHost, let fleet else { return nil }
        let selected = fleet.selectedHostID
        let liveKnown = nativeRuntime != nil && agents.knowsProfiles
        var bots: [SimpleBotsBot] = [], latest: [String: SimpleBotsLatest] = [:], pinned: [String] = []
        var groups: [SimpleBotsGroup] = []
        for host in fleet.hosts {
            if host.id == selected, liveKnown {
                let live = agents.profiles.map { SimpleBotsBot($0, hostID: host.id, imageURL: agents.avatarURL(for: $0)) }
                bots += live
                let summaries = sessionCatalog.recentSummaries(includeCronSessions: false)
                latest.merge(SimpleBotsHomeProjection.latestChats(summaries, bots: live.map { ($0.id, $0.profileID) }
                )) { _, new in new }
                pinned += agents.pinnedAgentIDs.map { FleetID.make(host.id, $0) }
                groups += SimpleBotsHomeProjection.groups(summaries, rooms: botModeRooms.catalogRooms, hostID: host.id,
                                                          bots: live, listsByKey: true)
            } else {
                var hostBots: [SimpleBotsBot] = []
                for agent in fleet.agents(on: host.id) {
                    var bot = SimpleBotsBot(agent, imageURL: fleet.avatars.url(for: agent.avatarFile))
                    bot.isOnGatewayInUse = host.id == selected
                    hostBots.append(bot)
                    if let chat = fleet.latestChat(for: agent) {
                        latest[agent.id] = SimpleBotsLatest(preview: chat.preview, date: chat.updatedAt)
                    }
                    if agent.isPinned { pinned.append(agent.id) }
                }
                bots += hostBots
                groups += fleet.groups(on: host.id).map { group in
                    SimpleBotsGroup(group, members: (group.memberIDs ?? []).compactMap { id in
                        hostBots.first { $0.profileID == id }
                    })
                }
            }
        }
        let shown = bots.filter { !$0.isHidden }
        // The one picked on this device; else the gateway in use's primary bot, then its default one.
        let inUse = selected.flatMap { host in
            (agents.primaryAgentID ?? agents.profiles.first(where: \.isDefault)?.id).map { FleetID.make(host, $0) }
        }
        let primaryID = [settings.simpleBotsMultiPrimary, inUse].compactMap { $0 }
            .first { id in shown.contains { $0.id == id } }
            ?? shown.first { $0.hostID == selected && $0.isDefault }?.id ?? shown.first(where: \.isDefault)?.id
        return SimpleBotsGateways(
            selectedHostID: selected, bots: bots, latest: latest, pinnedIDs: pinned, primaryID: primaryID,
            filter: fleet.hosts.count > 1 ? fleet.hosts : nil,
            open: { open, hostID in openFleet(open, on: hostID) },
            setPinned: { bot, pin in
                if bot.profile != nil, bot.hostID == fleet.selectedHostID {
                    _ = pin ? agents.pinAgent(bot.profileID, limit: .max, counting: 0) : agents.unpinAgent(bot.profileID)
                } else if let agent = bot.fleetAgent {
                    fleet.setPinned(agent, pin)
                }
            },
            setPrimary: { bot in
                settings.simpleBotsMultiPrimary = bot.id
                if bot.profile != nil { _ = agents.setPrimaryAgent(bot.profileID) }
            },
            hide: { bot in
                guard let agent = bot.fleetAgent else { return }
                Task { @MainActor in
                    do { try await fleet.setHidden(agent, true) } catch {
                        actionErrorMessage = String(localized: "\(agent.name) couldn't be hidden. Try again.")
                    }
                }
            },
            refresh: {
                // Keep the primary bot put from now on, whichever gateway comes into use.
                if settings.simpleBotsMultiPrimary == nil, let primaryID { settings.simpleBotsMultiPrimary = primaryID }
                fleet.refresh()
            },
            groups: groups)
    }

    /// The bot's page over its chat, from its name in the chat's header or ⋯ › Bot page. It is pushed
    /// one turn of the run loop after the tap: pushed inside the tap's own update, the navigation
    /// stack sometimes kept the new path and showed nothing (the page never drew; about one tap in
    /// three in `HomeShellUITests`).
    func openBotPage(fromChat agentID: String) {
        DispatchQueue.main.async { [appState] in
            if case .simpleBotProfile(agentID, _)? = appState.path.last { return }
            appState.open(.simpleBotProfile(agentID: agentID))
        }
    }

    /// A bot's own Bot Chat, pushed with Back, whatever Settings › Chat › A bot opens says: what a
    /// Dashboard's Ask, Needs you and Work's background row lead to.
    func openSimpleBotChat(_ agentID: String) {
        openCanonicalAgentChat(agentID)
    }

    /// A new bot, made the way New agent makes one: a copy of the default bot's setup where the host can.
    func makeSimpleBotCreator() -> AgentEditorModel? {
        guard let owner = currentWorkspaceOwner else {
            return usesWorkspaceFixtures ? .creating(store: agents, processor: AvatarImageProcessor()) : nil
        }
        let capabilities = currentWorkspaceCapabilities
        guard usesWorkspaceFixtures || capabilities.supports(.profilesCreate, owner: owner, profileID: nil) else {
            return nil
        }
        return .creating(
            store: agents, processor: AvatarImageProcessor(),
            profileCloneSupport: capabilities.supports(.profilesClone, owner: owner, profileID: nil)
                ? .nativeBundleOnly
                : .unavailable("Native profile cloning is not available on this connection."),
            isCurrent: { currentWorkspaceOwner?.signIn == owner.signIn })
    }

    func simpleBotProfileContext(for agentID: String) -> SimpleBotProfileContext {
        let owner = currentWorkspaceOwner
        let canEdit = usesWorkspaceFixtures
            || (owner.map { currentWorkspaceCapabilities.supports(.profilesEdit, owner: $0, profileID: agentID) } ?? false)
        let agent = agents.profiles.first { $0.id == agentID }
        let capabilities = currentWorkspaceCapabilities
        let editReason: String? = canEdit ? nil : owner.map {
            AgentActionsPresentation.unavailableMessage(
                capabilities.availability(for: .profilesEdit, owner: $0, profileID: agentID))
                ?? WorkspaceUnavailableReason.unsupportedOperation.message
        } ?? WorkspaceUnavailableReason.notConnected.message
        let canDuplicate = workspaceConnections?.cloneClient != nil
            && owner.map { capabilities.supports(.profilesClone, owner: $0, profileID: agentID) } == true
        return SimpleBotProfileContext(
            agents: agents, scheduledTasks: featureStore.scheduledTasks,
            screenService: makeBotScreenService(), screenChats: agent.map(botScreenChats(for:)) ?? [],
            canEdit: canEdit,
            onOpenChat: { openSimpleBotChat($0) },
            onOpenRoutine: { openScheduledTask($0) },

            makeModelDefaults: { id in
                let capabilities = currentWorkspaceCapabilities
                guard usesWorkspaceFixtures || owner.map({
                    capabilities.supports(.modelsRead, owner: $0, profileID: id)
                        && capabilities.supports(.agentDefaultsEdit, owner: $0, profileID: id)
                }) == true else { return nil }
                return AgentRuntimeDefaultsEditorModel(agentID: id, client: agentRuntimeDefaults)
            },
            makeHelperModels: { id in makeHelperModels(for: id) },
            makeVoiceSettings: { id in makeSimpleBotVoiceSettings(for: id) },
            makeCredentialVault: { makeCredentialVault(for: $0) },
            makeAdvancedOptions: { makeAdvancedOptions(for: $0) },
            makeMarketplace: { makeMarketplace(for: $0) },
            makeCoreFiles: { makeCoreFiles(for: $0) },
            makeProjects: { makeBotProjects(for: $0) },
            onProjectChanged: { botProjectChanged($0) },
            makeConnections: { makeBotConnections(for: $0) },
            makeFilesSource: { makeSimpleBotFilesSource() },
            makeMediaClient: { makeSimpleBotMediaClient() },
            showsHiddenFiles: settings.nerdModeEnabled,
            dashboard: SimpleBotDashboardHooks(
                shellBoard: agentBoard,
                todayBoards: home.todayBoards,
                shellBoardKey: { agentBoardClientKey },
                configureShellBoard: { await configureAgentBoard($0) },
                onAsk: { id, text in askSimpleBot(id, text, fillsBlanks: false) },
                onSend: { id, text in askSimpleBot(id, text, fillsBlanks: false, sendsAtOnce: true) },
                onBlueprint: { id, text in askSimpleBot(id, text, fillsBlanks: true) }),
            editUnavailableReason: editReason,
            makeEditor: { profile in
                guard owner != nil || usesWorkspaceFixtures else { return nil }
                let signIn = owner?.signIn
                return .editing(profile, store: agents, processor: AvatarImageProcessor(),
                                isCurrent: { currentWorkspaceOwner?.signIn == signIn })
            },
            // The page is pushed only once its computer is the one in use (`performFleetOpen`).
            openingComputer: nil,
            onNewChat: { startNewChat(explicitAgentID: $0) },
            onOpenChats: { openSessions(filteredTo: $0) },
            pinning: BotProfilePinning(isPinned: { agents.isPinned($0) }, canPin: { agents.canPin($0) },
                                       setPinned: { id, pin in _ = pin ? agents.pinAgent(id) : agents.unpinAgent(id) }),
            offersShortcuts: usesWorkspaceFixtures || (nativeRuntime != nil && owner != nil),
            makeDuplicate: canDuplicate ? { profile in
                guard let owner, let client = workspaceConnections?.cloneClient else { return nil }
                return AgentDuplicateModel(source: profile, owner: owner, client: client,
                                           isCurrent: { currentWorkspaceOwner == owner })
            } : nil,
            // Manage bots is Hermes' profile page (sticky default, archives, the setup command).
            // OpenClaw has none of those: a bot is renamed in its editor and deleted from ⋯.
            onManageBots: workspaceConnections?.hosts.selectedHost?.isOpenClaw != true ? { id in
                _ = openLifecycleDestination(.profileLifecycle, reattaching: false, profileID: id)
            } : nil,
            deletion: agentDeletionAction
        )
    }

    /// A bot's helper task models (Default Model › Advanced), read and saved like Hermes tools ›
    /// Models does. Demo runs use the same made-up host as that page.
    func makeHelperModels(for agentID: String) -> AgentHelperModelsModel? {
        // OpenClaw's subagent model lives in the runtime defaults editor.
        guard workspaceConnections?.hosts.selectedHost?.isOpenClaw != true else { return nil }
        #if DEBUG
        if usesWorkspaceFixtures, let owner = administrationOwner {
            let transport = DemoModels.transport
            return AgentHelperModelsModel(agentID: agentID, client: DirectHermesModelAdministrationClient(
                rpc: transport, http: transport, owner: owner, currentOwner: { administrationOwner }))
        }
        #endif
        guard let owner = currentWorkspaceOwner,
              let direct = workspaceConnections?.hosts.selectedWorkspace?.nativeClient,
              currentWorkspaceCapabilities.supports(.modelsRead, owner: owner, profileID: agentID) else { return nil }
        return AgentHelperModelsModel(agentID: agentID, client: DirectHermesModelAdministrationClient(
            rpc: direct, http: direct, owner: owner, currentOwner: { currentWorkspaceOwner }))
    }

    /// The bot's own chat with the text in its message box (a Dashboard's Ask, Do it or template).
    /// It's the Bot Chat, history and all; only an empty message box takes the text.
    /// `sendsAtOnce`: Let's do it sends the text there instead, and the box stays as it was.
    func askSimpleBot(_ agentID: String, _ text: String, fillsBlanks: Bool, sendsAtOnce: Bool = false) {
        appState.leaveComposerText(text, fillsBlanks: fillsBlanks, sendsAtOnce: sendsAtOnce, agentID: agentID)
        openSimpleBotChat(agentID)
    }

    /// Each bot's own folder on the computer, read through the connection of the moment.
    func makeSimpleBotFilesSource() -> (any SimpleBotFilesSource)? {
        if usesWorkspaceFixtures, workspaceConnections?.isDirectSelected != true { return SimpleBotDemoFiles() }
        guard let connections = workspaceConnections else { return nil }
        return SimpleBotHostFiles { [weak connections] in
            guard let connections, let owner = connections.owner,
                  let http = connections.hosts.selectedWorkspace?.nativeClient else { return nil }
            return .init(owner: owner, http: http)
        }
    }

    /// The bot's photos and videos, as the full app's Files › Media reads them.
    func makeSimpleBotMediaClient() -> (any AgentMediaClient)? {
        if usesWorkspaceFixtures, workspaceConnections?.isDirectSelected != true { return DemoAgentMediaClient.shared }
        guard let connections = workspaceConnections else { return nil }
        return SimpleBotHostMedia { [weak connections] in
            guard let connections, let owner = connections.owner, let workspace = connections.workspace else { return nil }
            return (workspace, owner)
        }
    }

    /// The demo copy while fixtures are on, else the connected computer's config.
    func makeSimpleBotHostConfiguration() -> (any SimpleBotHostConfiguring)? {
        usesWorkspaceFixtures && workspaceConnections?.isDirectSelected != true
            ? SimpleBotDemoConfiguration.shared
            : currentWorkspaceOwner.map { _ in
                SimpleBotWorkspaceConfiguration(workspace: { [weak workspaceConnections] in workspaceConnections?.workspace })
            }
    }

    /// The bot's voice: its own voice type, kept on this device for its computer, and its speech
    /// provider on that computer through the connection of the moment, so a reconnect gets a store of
    /// its own (`SimpleBotVoiceModel`). The demo copy while fixtures are on and no computer is connected.
    func makeSimpleBotVoiceSettings(for agentID: String) -> SimpleBotVoiceSettings? {
        guard let computer = currentWorkspaceOwner?.cacheScopeID else { return nil }
        let connections = workspaceConnections
        #if DEBUG
        if usesWorkspaceFixtures, connections?.isDirectSelected != true {
            let preview = voiceSettingsPreview
            return SimpleBotVoiceSettings(settings: settings, computer: computer,
                connection: { "fixture-voice-settings" },
                makeStore: { VoiceSettingsStore(agentID: agentID, client: preview, isCurrent: { true }) })
        }
        #endif
        guard let connections else { return nil }
        if connections.hosts.selectedHost?.isOpenClaw == true {
            return SimpleBotVoiceSettings(settings: settings, computer: computer,
                connection: { [weak connections] in connections?.owner?.cacheScopeID }, makeStore: { nil },
                gateway: { [weak connections] in
                    guard let connections, let owner = connections.owner, owner.cacheScopeID == computer,
                          let direct = connections.hosts.selectedWorkspace?.nativeClient else { return nil }
                    return direct.gatewayAdministration(profile: agentID, current: { [weak connections] in
                        connections?.owner == owner
                    })
                }, gatewayHost: workspaceHostName)
        }
        return SimpleBotVoiceSettings(settings: settings, computer: computer,
            connection: { [weak connections] in
                // The capabilities count too: a store can only be made once they say the computer speaks.
                guard let connections, let owner = connections.owner, owner.authority.kind == .direct else { return nil }
                let speaks = connections.capabilities.supports(.voiceOutput, owner: owner, profileID: agentID)
                return "\(owner.cacheScopeID):\(owner.authenticationGeneration):\(owner.connectionGeneration):\(speaks)"
            },
            makeStore: { [weak connections] in
                guard let connections, let owner = connections.owner, owner.authority.kind == .direct,
                      connections.capabilities.supports(.voiceOutput, owner: owner, profileID: agentID),
                      let workspace = connections.workspace else { return nil }
                let current: @MainActor () -> WorkspaceOwner? = { [weak connections] in connections?.owner }
                let host = DirectHermesVoiceSettingsClient(workspace: workspace, owner: owner, currentOwner: current)
                // This iPhone's or iPad's own voices, as in Settings › Voice.
                let client: any VoiceSettingsClient = OnDeviceSpeechEngine.isSupported
                    ? OnDeviceVoiceSettingsClient(host: host, computer: owner.cacheScopeID) : host
                return VoiceSettingsStore(agentID: agentID, client: client,
                                          options: DirectHermesVoiceOptionsClient.connected(connections),
                                          isCurrent: { current() == owner })
            })
    }
}
