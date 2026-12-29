import Foundation
import Observation

/// Owns one native refresh independently of the SwiftUI task that requested it.
/// The owner can explicitly cancel this work when its host is suspended or
/// retired; view navigation cancellation does not cancel the refresh itself.
@MainActor
final class NativeWorkspaceRefreshFlight {
    private var current: (id: UUID, task: Task<Void, Never>)?

    func run(_ operation: @escaping @MainActor () async -> Void) async {
        if let current {
            await current.task.value
            return
        }

        let id = UUID()
        let task = Task { @MainActor in
            await operation()
        }
        current = (id: id, task: task)
        await task.value
        if current?.id == id { current = nil }
    }

    /// An invalidation that arrives during an older request must run once after
    /// that request, not join an outcome whose snapshot may predate the event.
    func runAfterCurrent(_ operation: @escaping @MainActor () async -> Void) async {
        while let previous = current {
            guard !Task.isCancelled else { return }
            await previous.task.value
            if current?.id == previous.id { current = nil }
        }
        guard !Task.isCancelled else { return }
        await run(operation)
    }

    func cancel() {
        let task = current?.task
        // Clear the admission before cancelling so a new foreground request
        // can start immediately. The old task's completion guard cannot clear
        // a replacement flight because its token is no longer current.
        current = nil
        task?.cancel()
    }
}

@MainActor
private final class NativeWorkspaceRefreshErrorBox {
    var error: (any Error)?
}

/// The bighelp plugin's state as the last refresh found it, kept with the connection it was read on.
/// The voice screen reads it to say why live voice can't start.
@MainActor
final class NativePluginStateRecord {
    private var reading: (owner: WorkspaceOwner, state: NativeWorkspaceRuntime.PluginState)?

    func record(_ state: NativeWorkspaceRuntime.PluginState, owner: WorkspaceOwner) {
        reading = (owner, state)
    }

    /// `.unknown` until a refresh on `owner`'s connection read the plugin.
    func state(for owner: WorkspaceOwner) -> NativeWorkspaceRuntime.PluginState {
        reading.flatMap { $0.owner == owner ? $0.state : nil } ?? .unknown
    }
}

@MainActor
@Observable
final class NativeWorkspaceRuntime {
    let authority: WorkspaceAuthority
    /// This computer's own pages; the tab and the first tab's view are the whole app's.
    let appState = AppState(home: .shared)
    let agents: AgentDirectoryStore
    let defaults: any AgentRuntimeDefaultsClient
    let sessions: SessionCatalogStore
    let scheduledTasks: ScheduledTasksStore
    @ObservationIgnored private var widgetPublisher: BighelpWidgetSnapshotPublisher?
    let rooms: BotModeRoomStore
    let projects: HermesWorkspaceStore
    let projectGitClient: any ProjectGitClient
    let personalities: PersonalityStore
    let skillsAndTools: SkillsAndToolsStore
    let unavailable = NativeWorkspaceUnavailableClient()
    let features: ShellFeatureStore
    let newChat: NewChatCoordinator
    let bridge: NativeWorkspaceSessionBridge
    private(set) var isRefreshing = false
    private(set) var isReady = false
    private(set) var isSuspended = false
    /// The connection that can make and open chats now: its agents are known and its open chats are
    /// attached again. The chat list and the other pages may still be loading, which a chat started
    /// outside the app (Ask an agent, the car, Start voice chat) never needs. Nil from a suspend until
    /// a refresh on the next connection gets that far.
    private(set) var chatsOwner: WorkspaceOwner?
    private var confirmedWidgetSessionOwner: WorkspaceOwner?
    private var unrecoveredActiveChatID: String?
    private(set) var errorMessage: String?
    private(set) var optionalFeatureMessage: String?
    @ObservationIgnored private let connections: WorkspaceConnectionStore
    @ObservationIgnored private let pluginStates: NativePluginStateRecord
    @ObservationIgnored private let stockGitBox: WorkspaceOwnedClientBox<any ProjectGitClient>
    @ObservationIgnored private let agentRepository: DemoRepository<[AgentProfile]>
    @ObservationIgnored private let resetClients: [@MainActor () -> Void]
    @ObservationIgnored private var retired = false
    @ObservationIgnored private var refreshID = UUID()
    @ObservationIgnored private let refreshFlight = NativeWorkspaceRefreshFlight()
    @ObservationIgnored private let activeSessionsFlight = NativeWorkspaceRefreshFlight()
    @ObservationIgnored private let transportRecoveryFlight = NativeWorkspaceRefreshFlight()
    @ObservationIgnored private let scheduledTasksFlight = NativeWorkspaceRefreshFlight()
    @ObservationIgnored private var invalidations: NativeWorkspaceInvalidationCoordinator?
    @ObservationIgnored private let resumeProgress: NativeSessionResumeProgressCoordinator
    @ObservationIgnored private weak var observedPromptStore: DirectHermesPromptStore?
    @ObservationIgnored private let promptObserverID = UUID()

    /// Throws `BighelpLocalPersistenceError.protectedDataUnavailable` while the phone is locked: the
    /// saved files open only once it's unlocked.
    init(connections: WorkspaceConnectionStore, authority: WorkspaceAuthority,
         settings: SettingsStore, userIdentity: UserIdentityStore, directory: URL,
         peerHosts: (any HermesBotModePeerHosts)? = nil,
         protectedData: any BighelpProtectedDataAvailabilityProviding = BighelpSystemProtectedDataAvailability()) throws {
        guard authority.kind == .direct else { throw WorkspaceClientError.ownerChanged }
        self.connections = connections
        self.authority = authority
        let pluginStates = NativePluginStateRecord()
        self.pluginStates = pluginStates
        let scope = authority.cacheScopeID
        let root = directory.appending(path: scope, directoryHint: .isDirectory)
        guard let preferences = UserDefaults(suiteName: "app.loopdy.native-workspace." + scope) else {
            throw DirectHermesError.secureStorageUnavailable
        }
        let bridge = try NativeWorkspaceSessionBridge(connections: connections, authority: authority, directory: root,
                                                      protectedData: protectedData,
                                                      listsScheduledRuns: { settings.showCronSessions },
                                                      listsKanbanWorkers: { settings.showKanbanSessions })
        self.bridge = bridge
        let resumeProgress = NativeSessionResumeProgressCoordinator()
        self.resumeProgress = resumeProgress
        let agentReadCache = DirectHermesAgentReadCache()
        let directoryBox = WorkspaceOwnedClientBox<any AgentDirectoryClient>(
            connections: connections, authority: authority
        ) { workspace, owner, current in
            DirectHermesAgentDirectoryClient(workspace: workspace, owner: owner, currentOwner: current, readCache: agentReadCache)
        }
        agentRepository = DemoRepository(directory: root, name: "native-agents", seed: [],
                                         protectedDataAvailability: protectedData)
        let savedAgents = try agentRepository.loadExistingPreservingSource() ?? []
        let agents = AgentDirectoryStore(
            client: WorkspaceAgentDirectoryProxy(box: directoryBox), defaults: preferences, profiles: savedAgents,
            avatarDirectoryProvider: { [agentRepository] in try? agentRepository.scopedAvatarsDirectory() },
            currentHostID: { scope }
        )
        agents.savesProfiles = { [agentRepository] in try? agentRepository.save($0) }
        self.agents = agents
        let defaultsBox = WorkspaceOwnedClientBox<any AgentRuntimeDefaultsClient>(
            connections: connections, authority: authority
        ) { workspace, owner, current in
            DirectHermesAgentRuntimeDefaultsClient(workspace: workspace, owner: owner, currentOwner: current)
        }
        let defaults = WorkspaceAgentDefaultsProxy(box: defaultsBox)
        self.defaults = defaults
        let modelCache = DirectHermesModelCatalogCache()
        let controlsBox = WorkspaceOwnedClientBox<DirectHermesSessionControlClient>(
            connections: connections, authority: authority
        ) { workspace, owner, current in
            DirectHermesSessionControlClient(workspace: workspace, owner: owner, currentOwner: current,
                                             resolveSession: { [weak bridge] in bridge?.currentCoordinate(for: $0) }, modelCache: modelCache)
        }
        let sessionControls = WorkspaceSessionControlProxy(box: controlsBox)
        let projectBox = WorkspaceOwnedClientBox<any HermesWorkspaceCatalogClient>(
            connections: connections, authority: authority
        ) { workspace, owner, current in
            DirectHermesProjectClient(workspace: workspace, owner: owner, currentOwner: current,
                                      resolveSession: { [weak bridge] in bridge?.currentCoordinate(for: $0) })
        }
        let projects = HermesWorkspaceStore(client: WorkspaceProjectsProxy(box: projectBox))
        self.projects = projects
        let gitBox = WorkspaceOwnedClientBox<any ProjectGitClient>(
            connections: connections, authority: authority, contextSensitive: true
        ) { [weak connections, weak bridge, weak projects] _, owner, current in
            guard let connections, connections.owner == owner,
                  let selected = connections.hosts.selectedWorkspace,
                  selected.connectionGeneration == owner.connectionGeneration,
                  let direct = selected.nativeClient,
                  let hostName = connections.selectedDirectHost?.name else {
                throw WorkspaceClientError.ownerChanged
            }
            return NativeStockGitCoordinator.makeProjectGitClient(
                hostName: hostName, rpc: direct, http: direct, owner: owner, currentOwner: current,
                resolveVisibleSession: { [weak bridge, weak projects] visibleID in
                    guard let coordinate = bridge?.currentCoordinate(for: visibleID), coordinate.owner == owner,
                          let projectID = projects?.workspaceID(forSessionID: visibleID) else { return nil }
                    return NativeStockGitVisibleSession(coordinate: coordinate, projectID: projectID)
                })
        }
        stockGitBox = gitBox
        projectGitClient = WorkspaceProjectGitProxy(box: gitBox)
        bridge.selectedFolderPath = { [weak connections, weak bridge] profile in
            guard let connections, let owner = connections.owner, owner.authority == authority,
                  let workspace = connections.workspace else { throw WorkspaceClientError.ownerChanged }
            let client = DirectHermesProjectClient(
                workspace: workspace, owner: owner, currentOwner: { [weak connections] in connections?.owner },
                resolveSession: { [weak bridge] in bridge?.currentCoordinate(for: $0) }
            )
            return try await client.selectedFolderPath(agentID: profile)
        }
        let scheduleBox = WorkspaceOwnedClientBox<any ScheduledTasksClient>(
            connections: connections, authority: authority, contextSensitive: true
        ) { [weak connections] workspace, owner, current in
            DirectHermesScheduledTasksClient(workspace: workspace, owner: owner, currentOwner: current,
                                             servingProfileID: workspace.nativeContext?.servingProfileID,
                                             http: connections?.hosts.selectedWorkspace?.nativeClient)
        }
        let scheduledTasks = ScheduledTasksStore(client: WorkspaceScheduledTasksProxy(box: scheduleBox), initialAgentID: nil)
        self.scheduledTasks = scheduledTasks
        let roomRepository = DemoRepository<[BotModeRoom]>(
            directory: root, name: BotModeRoomCacheSchema.repositoryName, seed: [],
            migrations: BotModeRoomCacheSchema.migrations, currentSchemaVersion: BotModeRoomCacheSchema.currentVersion
        )
        let rooms = BotModeRoomStore(client: unavailable, repository: roomRepository, executionEnabled: false)
        // Group chats with agents on the person's other computers reach them with their own sign-ins.
        rooms.crossComputerRoomsDirectory = root.appendingPathComponent("computer-rooms", isDirectory: true)
        rooms.peerHosts = peerHosts ?? RegistryRoomPeerHosts(registry: connections.hosts)
        self.rooms = rooms
        let repository = SessionContentRepository(directory: root, name: "native-sessions-v2", currentSchemaVersion: 2)
        let sessions = SessionCatalogStore(
            client: bridge, repository: repository, forkClient: unavailable,
            nativeFork: { [weak bridge] record, itemID in
                guard let bridge else { throw WorkspaceClientError.ownerChanged }
                return try await bridge.fork(record: record, throughItemID: itemID)
            },
            defaults: preferences, currentHostID: { scope }, defaultActivityVisibility: { settings.chatActivityVisibility }
        )
        self.sessions = sessions
        bridge.onSessionContextChange = { [weak connections, weak sessions] owner, snapshot in
            guard connections?.owner == owner, owner.authority == authority else { return }
            sessions?.reconcileSessionContext(snapshot)
        }
        bridge.onSessionLivenessChange = { [weak connections, weak sessions] owner, id, isActive in
            guard connections?.owner == owner, owner.authority == authority else { return }
            sessions?.reconcileNativeSessionLiveness(id: id, isActive: isActive)
        }
        personalities = PersonalityStore(client: WorkspacePersonalityProxy { [weak connections, weak agents] in
            guard let connections, let owner = connections.owner, owner.authority == authority,
                  let workspace = connections.workspace,
                  let profile = agents?.resolvedAgent(explicitID: nil)?.id else { throw WorkspaceClientError.transportUnavailable }
            return DirectHermesPersonalityClient(workspace: workspace, owner: owner, profileID: profile,
                currentOwner: { [weak connections, weak agents] in
                    guard agents?.resolvedAgent(explicitID: nil)?.id == profile else { return nil }
                    return connections?.owner
                })
        })
        let skillsBox = WorkspaceOwnedClientBox<any HermesSkillsAndToolsCatalogClient>(
            connections: connections, authority: authority
        ) { workspace, owner, current in
            DirectHermesSkillsAndToolsClient(workspace: workspace, owner: owner, currentOwner: current)
        }
        skillsAndTools = SkillsAndToolsStore(client: WorkspaceSkillsAndToolsProxy(box: skillsBox))
        let slashCommandsBox = WorkspaceOwnedClientBox<any SlashCommandCatalogClient>(
            connections: connections, authority: authority
        ) { workspace, owner, current in
            DirectHermesSlashCommandCatalogClient(workspace: workspace, owner: owner, currentOwner: current)
        }
        let currentPromptStore: @MainActor () -> DirectHermesPromptStore? = { [weak connections] in
            guard let connections,
                  let owner = connections.owner,
                  owner.authority == authority,
                  let workspace = connections.hosts.selectedWorkspace,
                  workspace.connectionGeneration == owner.connectionGeneration else { return nil }
            return workspace.promptStore
        }
        let dashboard = DirectHermesDashboardDataSource(
            authority: authority, sessions: sessions, agents: agents,
            approvals: { [weak rooms] in
                var values: [DirectHermesDashboardApproval] = []
                if let rooms {
                    values = rooms.rooms.flatMap { room in
                        rooms.pendingApprovals(roomID: room.id).map {
                            .hostedRoom($0, roomName: room.title)
                        }
                    }
                }
                values += currentPromptStore()?.dashboardApprovals() ?? []
                return values
            },
            clarifications: {
                currentPromptStore()?.dashboardClarifications() ?? []
            },
            approvalResponder: { [weak rooms, weak connections, weak bridge] approval, decision in
                guard let connections, let owner = connections.owner,
                      owner.authority == authority else {
                    throw WorkspaceClientError.ownerChanged
                }
                if let store = currentPromptStore(), store.containsApproval(presentationID: approval.id) {
                    guard let bridge else { throw WorkspaceClientError.ownerChanged }
                    try await bridge.respondToPromptApproval(presentationID: approval.id, decision: decision)
                    guard connections.owner == owner else { throw WorkspaceClientError.ownerChanged }
                    return
                }
                guard let rooms, decision == .once || decision == .deny,
                      let pending = rooms.rooms.flatMap({ rooms.pendingApprovals(roomID: $0.id) })
                        .first(where: { $0.id == approval.id }) else {
                    throw DirectHermesWorkspaceError.expiredPrompt
                }
                _ = try await rooms.resolveNativeApproval(roomID: pending.roomID,
                    approval: pending, choice: decision == .once ? .once : .deny)
            },
            clarificationResponder: { [weak connections, weak bridge] clarification, response in
                guard let connections, let owner = connections.owner,
                      owner.authority == authority,
                      currentPromptStore() != nil, let bridge else {
                    throw WorkspaceClientError.ownerChanged
                }
                try await bridge.respondToPromptClarification(presentationID: clarification.id, answer: response)
                guard connections.owner == owner else { throw WorkspaceClientError.ownerChanged }
            },
            structuredClarificationResponder: { [weak connections, weak bridge] clarification, response in
                guard let connections, let owner = connections.owner,
                      owner.authority == authority,
                      currentPromptStore() != nil, let bridge else {
                    throw WorkspaceClientError.ownerChanged
                }
                try await bridge.respondToPromptClarification(presentationID: clarification.id, response: response)
                guard connections.owner == owner else { throw WorkspaceClientError.ownerChanged }
            },
            defaults: preferences,
            isCurrentOwner: { [weak connections] in connections?.owner?.authority == authority }
        )
        let generatedMediaBox = WorkspaceOwnedClientBox<DirectHermesGeneratedMediaClient>(
            connections: connections, authority: authority
        ) { workspace, owner, current in
            DirectHermesGeneratedMediaClient(workspace: workspace, owner: owner, currentOwner: current,
                                             cache: .shared, remoteFetch: LinkPreviewLoader.live.fetch)
        }
        let mediaResolver = WorkspaceGeneratedMediaProxy(box: generatedMediaBox)
        bridge.attachmentResolver = mediaResolver
        bridge.speakerNote = DirectHermesChatSpeakerNote(
            currentWorkspace: { [weak connections] in connections?.workspace },
            name: { [weak userIdentity] in userIdentity?.identity.name ?? "" },
            pluginFeatures: { [weak connections] in connections?.workspace?.nativeContext?.features ?? [] }
        )
        bridge.agentTalk = DirectHermesAgentTalkReader(currentWorkspace: { [weak connections] in connections?.workspace })
        bridge.bigFileHost = DirectHermesBigFileUploadHost { [weak connections] in
            guard let connections, let owner = connections.owner, let workspace = connections.workspace,
                  let client = connections.hosts.selectedWorkspace?.nativeClient else { return nil }
            return .init(workspace: workspace, client: client, owner: owner)
        }
        let replyVoices = ReplyVoiceCache()
        let draftJournal = ChatDraftJournal(repository: DemoRepository<[String: ChatDraftJournal.Entry]>(
            directory: root, name: "native-chat-drafts", seed: [:]
        ))
        let features = ShellFeatureStore(
            timing: .immediate, catalog: sessions, draftJournal: draftJournal, agents: agents, agentRuntimeDefaults: defaults,
            allowsNewChatAgentDefaults: false,
            botModeRooms: rooms, userIdentity: userIdentity, scheduledTasks: scheduledTasks,
            dashboardSource: dashboard, approvalRequestLoader: dashboard, approvalClient: dashboard,
            conversationClient: { [weak bridge] record, _ in
                bridge?.conversationClient(for: record) ?? NativeWorkspaceUnavailableClient()
            },
            conversationPrepared: { [weak connections, weak bridge] model, client in
                bridge?.bind(model, client: client)
                guard let native = client as? DirectHermesConversationClient,
                      let coordinate = bridge?.currentCoordinate(for: model.conversationID),
                      let source = connections?.nativeInvalidationSource(authority: authority) else { return }
                resumeProgress.bind(
                    model: model, client: native, coordinate: coordinate, source: source
                )
            },
            navigationWorkspaceOwner: { [weak connections] in
                guard let owner = connections?.owner, owner.authority == authority else { return nil }
                return owner
            },
            nativeWarmSessionIsCurrent: { [weak bridge] record, model in
                bridge?.isWarmSession(record, model: model) == true
            },
            // Found when voice needs it, not when it opens: right after launch the connection may not be ready.
            voiceClient: { [weak connections, weak bridge] record, _ in
                DeferredVoiceSessionClient(currentKey: { [weak connections] in
                    guard let owner = connections?.owner, owner.authority == authority else { return nil }
                    return owner
                }, make: { [weak connections, weak bridge] in
                    guard let connections, let owner = connections.owner, owner.authority == authority,
                          let workspace = connections.workspace,
                          let conversation = bridge?.conversationClient(for: record) as? DirectHermesConversationClient,
                          let coordinate = bridge?.currentCoordinate(for: record.id), coordinate.owner == owner else {
                        return nil
                    }
                    let profile = coordinate.profileID
                    let output = OnDeviceRoutedSpeechOutput(
                        host: DirectHermesVoiceSpeechOutput(workspace: workspace, owner: owner, profileID: profile,
                            currentOwner: { [weak connections] in connections?.owner }),
                        choice: { OnDeviceVoiceChoices.shared.choice(computer: scope, agentID: profile) })
                    let transcriber = connections.hosts.selectedWorkspace?.nativeClient?.makeVoiceTranscriber(
                        profileID: coordinate.profileID, owner: owner,
                        currentOwner: { [weak connections] in connections?.owner })
                    return DirectHermesVoiceSessionClient(conversation: conversation, output: output,
                                                          speechRate: { settings.voiceSpeed.hermesTTSSpeed },
                                                          transcriber: transcriber)
                })
            },
            voiceHoldMusicEnabled: { settings.voiceHoldMusicEnabled },
            // Auto TTS: the chat's agent reads its replies aloud, at media volume.
            replySpeech: { [weak connections, weak bridge] record in
                guard let connections, let owner = connections.owner, owner.authority == authority,
                      let workspace = connections.workspace,
                      let coordinate = bridge?.currentCoordinate(for: record.id), coordinate.owner == owner else {
                    return nil
                }
                let profile = coordinate.profileID
                return replyVoices.output(chat: record.id, owner: owner, profile: profile) {
                    OnDeviceRoutedSpeechOutput(
                        host: DirectHermesVoiceSpeechOutput(workspace: workspace, owner: owner, profileID: profile,
                            playback: AVAudioPlayerVoicePlayback(use: .playback),
                            currentOwner: { [weak connections] in connections?.owner }),
                        use: .playback,
                        choice: { OnDeviceVoiceChoices.shared.choice(computer: scope, agentID: profile) })
                }
            },
            // The chat's Speak button: the computer's voice with no on-device voice in front of
            // it, because the point is the agent saying it again in the voice it was tuned with.
            hostReplySpeech: { [weak connections, weak bridge] record in
                guard let connections, let owner = connections.owner, owner.authority == authority,
                      let workspace = connections.workspace,
                      let coordinate = bridge?.currentCoordinate(for: record.id), coordinate.owner == owner else {
                    return nil
                }
                let profile = coordinate.profileID
                return DirectHermesVoiceSpeechOutput(workspace: workspace, owner: owner, profileID: profile,
                    playback: AVAudioPlayerVoicePlayback(use: .playback),
                    currentOwner: { [weak connections] in connections?.owner })
            },
            sessionControlMessaging: sessionControls,
            slashCommandCatalogClient: WorkspaceSlashCommandCatalogProxy(box: slashCommandsBox),
            generatedMediaResolver: mediaResolver,
            nativeModelEvicted: { [weak bridge] id, model in
                bridge?.releaseCachedSession(id: id, modelIdentity: model)
            },
            recentModelHistory: RecentModelHistoryStore(defaults: preferences, scopeID: { scope }),
            midSessionBehavior: { settings.midSessionChatBehavior }
        )
        self.features = features
        features.teamCallServices = DirectHermesTeamCallServices(connections: connections, authority: authority)
        bridge.onSessionTodosChange = { [weak connections, weak features] owner, snapshot in
            guard connections?.owner == owner, owner.authority == authority else { return }
            features?.acceptSessionTodos(snapshot)
        }
        bridge.onNativeSubagentRosterChange = { [weak connections, weak features] owner, id, client, items in
            guard connections?.owner == owner, owner.authority == authority else { return }
            features?.acceptNativeSubagentRoster(items, sessionID: id, client: client)
        }
        bridge.onSessionRetired = { [weak features] id in features?.retireNavigationSession(id: id) }
        // Sessions is the initial root tab. Prepare its stable model before
        // mounting the shell; ShellFeatureStore is not an observable store.
        _ = features.prepareSessions()
        // What a call needs on this connection: the computer, its plugin's list and the chat's session.
        typealias VoiceGround = (owner: WorkspaceOwner?, workspace: DirectHermesWorkspaceClient?,
                                 coordinate: WorkspaceSessionCoordinate?)
        let voiceGround: (SessionRecord) -> VoiceGround = { [weak connections, weak bridge] session in
            let owner = connections?.owner.flatMap { $0.authority == authority ? $0 : nil }
            let workspace = owner == nil ? nil : connections?.workspace
            let coordinate = bridge?.currentCoordinate(for: session.id).flatMap { $0.owner == owner ? $0 : nil }
            return (owner, workspace, coordinate)
        }
        let voiceCheck: (SessionRecord, VoiceGround) -> LiveVoiceUnavailable? = { session, ground in
            LiveVoiceUnavailable.reason(
                connected: ground.workspace != nil, features: ground.workspace?.voiceFeatures,
                plugin: ground.owner.map { pluginStates.state(for: $0) } ?? .unknown,
                isDirectChat: session.kind == .direct, chatReady: ground.coordinate?.storedSessionID != nil,
                openClaw: ground.workspace?.usesOpenClaw == true
            )
        }
        features.configureLiveVoiceFactory(check: { voiceCheck($0, voiceGround($0)) }) { [weak connections] session, agent, chat in
            let (owner, workspace, coordinate) = voiceGround(session)
            if let reason = voiceCheck(session, (owner, workspace, coordinate)) { return .failure(reason) }
            guard let connections, let owner, let workspace, let coordinate,
                  let stored = coordinate.storedSessionID else { return .failure(.connecting) }
            let voiceOwner = LiveVoiceOwner(hostID: authority.cacheScopeID,
                authorizationID: owner.authenticationGeneration.uuidString + ":" + owner.connectionGeneration.uuidString,
                agentID: coordinate.profileID, sessionID: stored)
            // Who is talking and where, for a plugin that briefs the voice model with it.
            let context = LiveVoiceCallContext.offerContext(
                features: workspace.nativeContext?.features ?? [], agentName: agent?.name,
                personName: { [weak userIdentity] in userIdentity?.identity.name }, place: .shared)
            // `voiceFeatures`: an OpenClaw Gateway saves a call's lines itself and has no plugin to list that.
            let spoken = Self.spokenTurns(for: voiceOwner, features: workspace.voiceFeatures ?? [],
                                          connections: connections, authority: authority, chat: chat)
            let voice = NativeLiveVoiceSession(owner: voiceOwner, operation: { operation, payload in
                try await workspace.perform(operation, payload: payload, owner: owner)
            }, isCurrent: { [weak connections] in connections?.owner == owner },
            closeCleanupFactory: { [weak workspace] voiceID in
                workspace?.makeNativeVoiceCloseCleanup(
                    agentID: voiceOwner.agentID, sessionID: voiceOwner.sessionID, voiceID: voiceID
                )
            }, submit: { [weak chat] text, context in
                guard let chat else { throw LiveVoiceControlError.wrongOwner }
                return try await chat.runNativeVoiceRequest(text, voiceContext: context)
            }, context: context, spoken: spoken)
            return .success(voice.makeModel(agentName: agent?.name ?? "Hermes"))
        }
        // Native creation already captures the verified selected cwd before
        // mutation; do not perform a second post-create workspace move.
        newChat = NewChatCoordinator(appState: appState, agents: agents, catalog: sessions,
                                    prepare: { features.prepareNewChat($0) })
        resetClients = [modelCache.clear, agentReadCache.clear, directoryBox.reset, defaultsBox.reset, controlsBox.reset, projectBox.reset, gitBox.reset, scheduleBox.reset, skillsBox.reset]
        invalidations = NativeWorkspaceInvalidationCoordinator(
            currentSource: { [weak connections] in
                connections?.nativeInvalidationSource(authority: authority)
            },
            refreshSessions: { [weak self] source in
                await self?.refreshActiveSessionsAfterInvalidation(expectedOwner: source.owner)
            },
            refreshScheduledTasks: { [weak self] source in
                await self?.refreshScheduledTasksAfterInvalidation(expectedOwner: source.owner)
            },
            publish: { [weak connections] source, notice in
                connections?.publishInvalidation(notice, source: source)
                guard connections?.nativeInvalidationSource(
                    authority: source.owner.authority
                ) == source else { return }
                if case .resumeProgress(let progress) = notice {
                    resumeProgress.receive(progress, source: source)
                }
            }
        )
        features.configureCanonicalSessionReentry { [weak self] record, model in
            guard let self else { throw WorkspaceClientError.ownerChanged }
            try await self.reenterCanonicalSession(record: record, model: model)
        }
        features.configureNativeWarmSessionRefresh { [weak self] record, model in
            guard let self else { throw WorkspaceClientError.ownerChanged }
            try await self.refreshWarmSessionMetadata(record: record, model: model)
        }
        if let promptStore = currentPromptStore() {
            observedPromptStore = promptStore
            promptStore.addObserver(id: promptObserverID) { [weak features, weak connections, weak promptStore, weak agents] in
                guard connections?.owner?.authority == authority else { return }
                if let promptStore {
                    BighelpPromptAlerts.shared.receive(promptStore.waitingPrompts()) { profile in
                        agents?.profiles.first { $0.id == profile }?.name
                    }
                }
                Task { @MainActor [weak features] in
                    await features?.dashboardModel.refreshAfterExternalChange()
                }
            }
        }
        bridge.onUnknownRuntimeEvent = { [weak self] owner in
            guard let self, !self.retired, self.connections.owner == owner,
                  owner.authority == self.authority else { return }
            self.scheduleActiveSessionsRefresh(expectedOwner: owner)
        }
        // A runtime serves the host selected when it's made; another host gets a new one.
        let hostID = connections.hosts.selectedHostID?.uuidString
        widgetPublisher = BighelpWidgetSnapshotPublisher(sessions: sessions, scheduledTasks: scheduledTasks, agents: agents,
                                                         hostID: hostID, saved: BighelpWidgetSnapshot.load(gateway: hostID),
                                                         isLive: { [weak self] in self?.isSuspended == false && self?.retired == false },
                                                         sessionsAreLive: { [weak self] in
                                                             guard let self, let owner = self.connections.owner else { return false }
                                                             return self.confirmedWidgetSessionOwner == owner
                                                         })
        // A refresh found open chats whose runtimes Hermes ended (the app was away): resume them in place.
        bridge.onRetainedStreamsNeedResume = { [weak self] in
            guard let self, let owner = self.connections.owner, owner.authority == self.authority else { return }
            Task { @MainActor [weak self] in
                await self?.recoverRetainedSessionsAfterTransportReconnect(expectedOwner: owner)
            }
        }
    }

    /// The widgets get this computer's data now, not after the usual pause (a background refresh).
    func publishWidgetsNow() {
        widgetPublisher?.publishNow()
    }

    /// Features the bighelp plugin serves (from its `/native/context`), not Hermes itself.
    static let pluginCapabilities: Set<WorkspaceCapability> = [
        .liveVoice, .wikiRead, .wikiEdit, .wikiDisconnect, .cardTemplates, .cards, .forms, .cloudNotifications,
        .phoneTools, .projectChangesRead, .agentBoard, .agentBoardFeedback, .agentBoardGoalCategories, .agentBoardFiles,
        .agentBoardAnswers, .agentToday, .agentTodayDetail, .skillsImport,
    ]

    func refresh() async {
        await refreshFlight.run { [weak self] in
            await self?.performRefresh()
        }
        await retryUnrecoveredActiveChat()
    }

    /// Something on the computer changed what it serves (the bighelp plugin installed or turned on,
    /// its dashboard or gateway restarted). Reads it all again once a refresh under way ends, since
    /// that one may have read the computer from before the change, so new features and modes show.
    func reloadAfterHostChange() async {
        guard !retired, connections.owner?.authority == authority else { return }
        resetClients.forEach { $0() }
        await refreshFlight.runAfterCurrent { [weak self] in
            await self?.performRefresh()
        }
    }

    /// What the computer's dashboard does with the bighelp plugin, as a refresh found it.
    enum PluginState: Equatable, Sendable {
        /// Not read on this connection yet.
        case unknown
        case running
        /// Not installed, or installed and turned off.
        case notInstalled
        /// Installed and turned on, but the dashboard serving this app hasn't loaded it.
        case notLoaded
        /// The plugin's list didn't come for another reason (a dropped answer, a refused sign-in).
        case unreachable
    }

    /// Only a missing route says the dashboard hasn't loaded the plugin; Hermes' own plugin list
    /// then says whether it's there at all.
    private static func pluginState(after error: any Error, store: DirectHermesWorkspaceStore) async -> PluginState {
        guard case WorkspaceClientError.unavailable(.pluginRequired) = error else { return .unreachable }
        if store.savedConnection?.isOpenClaw == true { return .notInstalled }
        guard let list = try? await store.managePlugins(["action": .string("list")]),
              let rows = try? HostInstalledPlugin.decodeList(list) else { return .unreachable }
        return rows.contains(where: \.configuredEnabled) ? .notLoaded : .notInstalled
    }

    /// Coming back must leave the open chat current. When the bulk recovery
    /// could not refresh it, try once more through Force Refresh's durable
    /// reattach path before asking the person to reopen it.
    private func retryUnrecoveredActiveChat() async {
        guard let id = unrecoveredActiveChatID else { return }
        unrecoveredActiveChatID = nil
        guard !retired, appState.activeConversationID == id else { return }
        do {
            try await features.forceRefreshSession(id: id)
        } catch is CancellationError {
        } catch {
            guard !retired, appState.activeConversationID == id else { return }
            errorMessage = "This chat could not be refreshed from Hermes. Reopen it to try again."
        }
    }

    func stockGitPresentation(profileID: String) throws -> NativeStockGitProjectPresentation {
        guard let coordinator = try stockGitBox.value() as? NativeStockGitCoordinator else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        return try coordinator.projectPresentation(profileID: profileID)
    }

    /// Refreshes the composite saved + process-local active inventory without
    /// repeating health, agents, projects, or other host bootstrap work.
    func refreshActiveSessions() async {
        guard let owner = connections.owner, owner.authority == authority else { return }
        await refreshActiveSessions(expectedOwner: owner)
    }

    private func reenterCanonicalSession(
        record: SessionRecord,
        model: ChatModel
    ) async throws {
        guard isReady, !retired,
              let owner = connections.owner, owner.authority == authority,
              sessions.session(id: record.id).map({ current in
                current.id == record.id && current.kind == record.kind
                    && current.agentIDs == record.agentIDs
                    && current.remoteStoredID == record.remoteStoredID
                    && DirectHermesIdentity.sameSessionSource(current.remoteSource, record.remoteSource)
              }) == true,
              bridge.retainsCanonicalSession(record, model: model) else {
            throw WorkspaceClientError.ownerChanged
        }
        let refreshed = try await bridge.reenterCanonicalSession(record, model: model)
        try require(owner)
        _ = try features.installSessionStateSnapshot(refreshed, source: record)
        try require(owner)
        guard bridge.isWarmSession(
            sessions.session(id: record.id) ?? refreshed.record,
            model: model
        ) else {
            throw WorkspaceClientError.ownerChanged
        }
    }

    private func refreshWarmSessionMetadata(
        record: SessionRecord,
        model: ChatModel
    ) async throws {
        guard isReady, !retired,
              let owner = connections.owner, owner.authority == authority,
              bridge.canRecoverRetainedSession(record, model: model) else {
            throw WorkspaceClientError.ownerChanged
        }
        // A warm read is not permission to revoke a healthy retained socket.
        try await reenterCanonicalSession(record: record, model: model)
        try require(owner)

        guard !isRefreshing, connections.owner == owner,
              bridge.isWarmSession(record, model: model) else { return }
        do {
            try await agents.load()
            try require(owner)
            try agentRepository.save(agents.profiles)
        } catch is CancellationError {
            throw CancellationError()
        } catch WorkspaceClientError.ownerChanged {
            throw WorkspaceClientError.ownerChanged
        } catch {
            // Keep the last usable directory; session recovery already applied.
        }
    }

    private func refreshActiveSessions(expectedOwner: WorkspaceOwner) async {
        await activeSessionsFlight.run { [weak self] in
            await self?.performActiveSessionsRefresh(expectedOwner: expectedOwner)
        }
    }

    private func refreshActiveSessionsAfterInvalidation(expectedOwner: WorkspaceOwner) async {
        await activeSessionsFlight.runAfterCurrent { [weak self] in
            await self?.performActiveSessionsRefresh(expectedOwner: expectedOwner)
        }
    }

    private func performActiveSessionsRefresh(expectedOwner: WorkspaceOwner) async {
        guard isReady, !retired,
              let owner = connections.owner,
              owner == expectedOwner,
              owner.authority == authority else { return }
        do {
            try await sessions.load(requireAuthoritativeRefresh: true)
            try require(owner)
            confirmedWidgetSessionOwner = owner
        } catch is CancellationError {
        } catch {
            // SessionCatalogStore retains usable saved state and the prior
            // confirmed live overlay on an incomplete read.
        }
    }

    private func refreshSessionsForBootstrap(owner: WorkspaceOwner, request: UUID) async throws {
        let result = NativeWorkspaceRefreshErrorBox()
        await activeSessionsFlight.runAfterCurrent { [self] in
            do {
                try require(owner, request: request)
                try await sessions.load(requireAuthoritativeRefresh: true)
                try require(owner, request: request)
                confirmedWidgetSessionOwner = owner
            } catch {
                result.error = error
            }
        }
        try require(owner, request: request)
        if let error = result.error { throw error }
    }

    private func scheduleActiveSessionsRefresh(expectedOwner: WorkspaceOwner) {
        Task { @MainActor [weak self] in
            await self?.refreshActiveSessions(expectedOwner: expectedOwner)
        }
    }

    private func refreshScheduledTasks(expectedOwner: WorkspaceOwner) async {
        await scheduledTasksFlight.run { [weak self] in
            await self?.performScheduledTasksRefresh(expectedOwner: expectedOwner)
        }
    }

    private func refreshScheduledTasksAfterInvalidation(expectedOwner: WorkspaceOwner) async {
        await scheduledTasksFlight.runAfterCurrent { [weak self] in
            await self?.performScheduledTasksRefresh(expectedOwner: expectedOwner)
        }
    }

    private func performScheduledTasksRefresh(expectedOwner: WorkspaceOwner) async {
        guard !retired,
              connections.owner == expectedOwner,
              expectedOwner.authority == authority else { return }
        await scheduledTasks.load()
        guard connections.owner == expectedOwner, !retired else { return }
    }

    /// Group chats' live activity (who is typing) comes from the plugin's
    /// room feed; without it a room shows only that Hermes is working.
    private func configureRoomActivity(workspace: any WorkspaceOperationPerforming, owner: WorkspaceOwner,
                                       features: Set<String>) {
        guard features.contains("native-room-activity-v1") else {
            rooms.configureNativeActivityClient(nil)
            return
        }
        rooms.configureNativeActivityClient(NativeHermesBotModeActivityClient(
            owner: owner, currentOwner: { [weak connections] in connections?.owner },
            includesResponding: features.contains("native-room-typing-v1")
        ) { operation, body in
            try await workspace.perform(operation.workspaceOperation, payload: body, owner: owner)
        })
    }

    private func performRefresh() async {
        guard !retired, let owner = connections.owner, owner.authority == authority,
              let workspace = connections.workspace else { suspend(); return }
        let request = UUID()
        refreshID = request
        isRefreshing = true
        errorMessage = nil
        rooms.configureDirectRooms(workspace: workspace, owner: owner, registry: connections.hosts, preservingCatalog: isReady)
        defer { if refreshID == request { isRefreshing = false } }
        do {
            let health = try await workspace.perform(.hostHealth, payload: [:], owner: owner)
            try DirectHermesReleaseContract.validateHealth(health)
            try require(owner, request: request)
            guard let directStore = connections.hosts.selectedWorkspace else {
                throw WorkspaceClientError.ownerChanged
            }
            let manifest = try await directStore.discoverCapabilityManifest(expectedOwner: owner.connectionGeneration)
            try require(owner, request: request)
            var supported = manifest.supportedOperations
            // Hermes' own list says nothing about the plugin. Until the plugin's list is read,
            // its features are unknown rather than missing, so no screen asks for an update
            // while a reconnect is still under way.
            var deniedRoomOperations = Set<WorkspaceCapability>()
            var pluginFeaturesKnown = false
            func publishCapabilities() throws {
                try require(owner, request: request)
                var availability = manifest.operationAvailability
                for key in deniedRoomOperations { availability[key] = .unavailable(.unsupportedOperation) }
                for capability in supported { availability[capability] = .available }
                if !pluginFeaturesKnown {
                    for capability in Self.pluginCapabilities where availability[capability] != .available {
                        availability[capability] = .unknown
                    }
                }
                try connections.installCapabilities(WorkspaceCapabilities(owner: owner, values: availability))
            }
            try publishCapabilities()
            // Hermes' group chat answer comes alongside the rest, not after the sessions, scheduled tasks
            // and projects below: New Group Chat shows as soon as Hermes answers.
            async let roomCatalog: Void = rooms.refreshNativeRoomCatalog()
            // Reattach the visible conversation before optional workspace reads.
            // Failures remain isolated; a deleted chat cannot disable features.
            let retained = bridge.retainedSessionIDs
            let failedSessions = try await NativeWorkspaceSessionRecovery.recover(
                retained, prioritizing: appState.activeConversationID,
                requireCurrent: { try self.require(owner, request: request) }
            ) { id in
                guard self.sessions.session(id: id) != nil else { return }
                let source = try self.sessions.restoreSessionContent(id: id)
                let recovered = try await self.sessions.refreshHeldHistory(id: id)
                try self.require(owner, request: request)
                _ = try self.features.installSessionStateSnapshot(recovered, source: source)
            }
            if let active = appState.activeConversationID, failedSessions.contains(active) {
                unrecoveredActiveChatID = active
            }
            // The chat on screen has no connection of its own when it opened while the host was
            // away, or this reconnect cut its open short. The recovery above reattaches only chats
            // that had one, so open it the way a tap does.
            if let active = appState.activeConversationID, !retained.contains(active) {
                features.openDetachedChat(id: active)
            }
            do {
                _ = try await workspace.perform(.nativeContext, payload: [:], owner: owner)
                optionalFeatureMessage = nil
                pluginStates.record(.running, owner: owner)
            } catch {
                try require(owner, request: request)
                optionalFeatureMessage = "Optional computer integrations are unavailable. Core access does not require them."
                let state = await Self.pluginState(after: error, store: directStore)
                try require(owner, request: request)
                if directStore.savedConnection?.isOpenClaw == true, state == .notInstalled {
                    optionalFeatureMessage = nil
                }
                pluginStates.record(state, owner: owner)
            }
            if let context = workspace.nativeContext {
                if context.features.contains("native-voice-v1") { supported.insert(.liveVoice) }
                if context.features.contains("native-wiki-v1") { supported.formUnion([.wikiRead, .wikiEdit]) }
                if context.features.contains("native-wiki-disconnect-v1") { supported.insert(.wikiDisconnect) }
                if context.features.contains("native-card-templates-v1") { supported.insert(.cardTemplates) }
                // Rich interactive cards (generative UI, including forms) and the
                // plugin notification channel are core plugin capabilities, not
                // versioned feature flags: a fetched native context means the
                // bighelp plugin is installed and serving them.
                if directStore.savedConnection?.isOpenClaw == true {
                    if context.features.contains("bighelp-openclaw-cards-v1") { supported.formUnion([.cards, .forms]) }
                    if context.features.contains("bighelp-openclaw-notifications-v1") { supported.insert(.cloudNotifications) }
                } else {
                    supported.formUnion([.cards, .forms, .cloudNotifications])
                }
                if context.features.contains("native-device-tools-v1") { supported.insert(.phoneTools) }
                if context.features.contains("bighelp-openclaw-git-v1"),
                   directStore.nativeClient?.openClaw?.scopes.contains("operator.admin") == true {
                    supported.formUnion([.projectChangesRead, .projectChangesEdit])
                }
                if context.features.contains("native-project-git-read-v1") { supported.insert(.projectChangesRead) }
                if context.features.contains("native-agent-board-v1") { supported.insert(.agentBoard) }
                if context.features.contains("native-agent-board-feedback-v1") { supported.insert(.agentBoardFeedback) }
                if context.features.contains("native-agent-board-goal-categories-v1") {
                    supported.insert(.agentBoardGoalCategories)
                }
                if context.features.contains("native-agent-board-files-v1") { supported.insert(.agentBoardFiles) }
                if context.features.contains("native-agent-board-answers-v1") { supported.insert(.agentBoardAnswers) }
                if context.features.contains(AgentTodayItem.feature) { supported.insert(.agentToday) }
                if context.features.contains(AgentTodayDetail.feature) { supported.insert(.agentTodayDetail) }
                if context.features.contains(DirectHermesSkillsAndToolsClient.importFeature) {
                    supported.insert(.skillsImport)
                }
            }
            var roomFeatures = workspace.nativeContext?.features ?? []
            if directStore.savedConnection?.isOpenClaw == true, supported.contains(.groupActivity) {
                roomFeatures.formUnion(["native-room-activity-v1", "native-room-typing-v1"])
            }
            configureRoomActivity(workspace: workspace, owner: owner, features: roomFeatures)
            // While "Share usage and diagnostics" is off, this computer is told to stop its own reports too.
            let telemetryHost = WorkspaceTelemetryHostEndpoint(
                workspace: workspace, owner: owner, features: { [weak workspace] in workspace?.nativeContext?.features ?? [] })
            Task { @MainActor in
                await TelemetryController.shared.hostConnected(telemetryHost, connection: owner.connectionGeneration)
            }
            pluginFeaturesKnown = true
            try publishCapabilities()
            try await agents.load()
            try require(owner, request: request)
            try agentRepository.save(agents.profiles)
            // OpenClaw advertises reads and writes independently. A successful
            // read can never upgrade a device's grants.
            let usesOpenClaw = directStore.savedConnection?.isOpenClaw == true
            if !usesOpenClaw { supported.formUnion(DirectHermesReleaseContract.profileOperations) }
            try publishCapabilities()
            connections.cloneClient = usesOpenClaw && !supported.contains(.profilesClone) ? nil : DirectHermesAgentProfileCloneClient(
                workspace: workspace, owner: owner, currentOwner: { [weak connections] in connections?.owner }
            )
            connections.openCanonicalSession = { [weak self] profile, expectedOwner in
                guard let self else { throw WorkspaceClientError.ownerChanged }
                try self.require(expectedOwner)
                let record = try await self.bridge.canonicalChat(profileID: profile)
                try self.require(expectedOwner)
                _ = try self.sessions.installWorkspaceRecord(record, ownerIsCurrent: { [weak self] in
                    self?.connections.owner == expectedOwner && self?.retired == false
                })
                return record.id
            }
            isReady = true
            chatsOwner = owner
            try await refreshSessionsForBootstrap(owner: owner, request: request)
            try require(owner, request: request)
            isSuspended = false
            // Core chat is now mounted and authoritative. Scheduled tasks,
            // project association and room discovery are presentation
            // features; publishing them must not delay the first send.
            await refreshScheduledTasks(expectedOwner: owner)
            try require(owner, request: request)
            if !usesOpenClaw, scheduledTasks.loadState == .loaded { supported.formUnion([.schedulesEdit, .schedulesRun]) }
            if let profile = agents.resolvedAgent(explicitID: nil) {
                let projectClient = DirectHermesProjectClient(
                    workspace: workspace, owner: owner, currentOwner: { [weak connections] in connections?.owner },
                    resolveSession: { [weak bridge] in bridge?.currentCoordinate(for: $0) }
                )
                do {
                    _ = try await projectClient.load(agentID: profile.id)
                    try require(owner, request: request)
                    if !usesOpenClaw { supported.formUnion([.projectsEdit, .sessionWorkspaceEdit]) }
                } catch {
                    try require(owner, request: request)
                    optionalFeatureMessage = "Project actions could not be verified. Refresh this computer before changing projects."
                }
            }
            await roomCatalog
            try require(owner, request: request)
            if usesOpenClaw && !rooms.nativeExecutionAvailable {
                // An installed coordinator can still decline this principal.
                let denied: Set<WorkspaceCapability> = [.groupsCreate, .groupsSend, .groupsRename, .groupsStop,
                    .groupsRetry, .groupsApprove, .groupsDisband, .groupPersonContext]
                supported.subtract(denied)
                // Override optimistic method discovery when publishing the final snapshot.
                deniedRoomOperations = denied
            } else if rooms.nativeExecutionAvailable {
                supported.formUnion([.groupsRead, .groupsCreate, .groupsSend, .groupsRename, .groupsStop,
                                     .groupsRetry, .groupsApprove, .groupsDisband])
            }
            try publishCapabilities()

        } catch {
            guard !retired, refreshID == request else { return }
            errorMessage = error is WorkspaceClientError
                ? error.localizedDescription : "Bighelp could not load this computer's data. No other computer or transport was used."
        }
    }

    func refreshLocalCache() async -> Bool {
        guard !retired, connections.owner?.authority == authority else { return false }
        // Keep drafts and the currently visible transcript while replacing cached reads.
        resetClients.forEach { $0() }
        await refresh()
        return errorMessage == nil && isReady
    }

    func receive(_ event: DirectHermesEvent) {
        if NativeWorkspaceInvalidationDecoder.handles(event.type) {
            guard let source = connections.nativeInvalidationSource(authority: authority) else { return }
            invalidations?.receive(event, source: source)
            return
        }
        bridge.receive(event)
        if event.type == "gateway.ready" || event.type == "session.reclaimed",
           let owner = connections.owner,
           owner.authority == authority {
            Task { @MainActor [weak self] in
                await self?.recoverRetainedSessionsAfterTransportReconnect(
                    expectedOwner: owner
                )
            }
        }
    }

    private func recoverRetainedSessionsAfterTransportReconnect(
        expectedOwner: WorkspaceOwner
    ) async {
        await transportRecoveryFlight.runAfterCurrent { [weak self] in
            guard let self, self.isReady, !self.retired,
                  self.connections.owner == expectedOwner else { return }
            do {
                let failed = try await self.bridge.recoverRetainedSessionsAfterTransportReconnect(
                    expectedOwner: expectedOwner,
                    prioritizing: self.appState.activeConversationID
                )
                if let active = self.appState.activeConversationID,
                   failed.contains(active) {
                    self.errorMessage = "This chat lost its live connection. Its text and draft are preserved; nothing was resent."
                }
            } catch is CancellationError {
            } catch {
                guard self.connections.owner == expectedOwner, !self.retired else { return }
                self.errorMessage = "The live chat connection could not be restored. Its text and draft are preserved; nothing was resent."
            }
        }
    }

    func suspend() {
        widgetPublisher?.publishNow()
        isSuspended = true
        chatsOwner = nil
        confirmedWidgetSessionOwner = nil
        refreshFlight.cancel()
        activeSessionsFlight.cancel()
        transportRecoveryFlight.cancel()
        scheduledTasksFlight.cancel()
        invalidations?.suspend()
        resumeProgress.suspend()
        features.cancelNavigationHydrations()
        sessions.cancelHistoryRefreshes()
        features.invalidateLiveVoice()
        refreshID = UUID()
        isRefreshing = false
        features.flushChatPersistence()
        bridge.suspend()
        rooms.configureNativeClient(nil, preservingCatalog: true)
        rooms.configureNativeActivityClient(nil)
    }

    /// `nextHostID`: the computer that takes over, whose saved copy the widgets show until it loads.
    func retire(nextHostID: UUID? = nil) {
        guard !retired else { return }
        let next = nextHostID.map { BighelpWidgetSnapshot.load(gateway: $0.uuidString) }
        widgetPublisher?.retire(next: next.flatMap { $0.hostID == nextHostID?.uuidString ? $0 : nil })
        widgetPublisher = nil
        observedPromptStore?.removeObserver(id: promptObserverID)
        observedPromptStore = nil
        suspend()
        retired = true
        resetClients.forEach { $0() }
        bridge.resetForAccountBoundary()
        features.resetForAccountBoundary()
    }

    private func install(_ supported: Set<WorkspaceCapability>, owner: WorkspaceOwner) throws {
        try require(owner)
        try connections.installCapabilities(WorkspaceCapabilities(
            owner: owner,
            values: Dictionary(uniqueKeysWithValues: WorkspaceCapability.allCases.map {
                ($0, supported.contains($0) ? .available : .unavailable(.unsupportedOperation))
            })
        ))
    }

    private func require(_ owner: WorkspaceOwner, request: UUID? = nil) throws {
        try Task.checkCancellation()
        guard !retired, connections.owner == owner, owner.authority == authority,
              request == nil || request == refreshID else { throw WorkspaceClientError.ownerChanged }
    }
}

/// Recovery is isolated by session, but cancellation and host changes still
/// invalidate the whole operation before any later session can be touched.
@MainActor
enum NativeWorkspaceSessionRecovery {
    static func recover(
        _ ids: [String], prioritizing activeID: String?,
        requireCurrent: () throws -> Void,
        hydrate: (String) async throws -> Void
    ) async throws -> Set<String> {
        var ordered = ids
        if let activeID, let index = ordered.firstIndex(of: activeID) {
            ordered.remove(at: index)
            ordered.insert(activeID, at: 0)
        }
        var failed = Set<String>()
        for id in ordered {
            try Task.checkCancellation()
            try requireCurrent()
            do {
                try await hydrate(id)
            } catch {
                try Task.checkCancellation()
                try requireCurrent()
                failed.insert(id)
            }
            try requireCurrent()
        }
        return failed
    }
}

/// Auto TTS keeps one voice per chat while its connection lasts, so the computer warms a voice
/// once, not before every reply. A new connection or agent gets a new one.
@MainActor
private final class ReplyVoiceCache {
    private var voices: [String: (owner: WorkspaceOwner, profile: String, output: any VoiceSpeechOutput)] = [:]

    func output(chat: String, owner: WorkspaceOwner, profile: String,
                make: () -> any VoiceSpeechOutput) -> any VoiceSpeechOutput {
        if let kept = voices[chat], kept.owner == owner, kept.profile == profile { return kept.output }
        // Voices from an earlier connection can't speak any more.
        voices = voices.filter { $0.value.owner == owner }
        let output = make()
        voices[chat] = (owner, profile, output)
        return output
    }
}

extension NativeWorkspaceRuntime {
    /// The journal of what calls say in this chat, for a computer whose plugin saves it there. Each send takes
    /// the connection to this computer that is current then, so lines a call left still go in after a
    /// reconnect; the chat reads what was saved, so the lines show in it.
    static func spokenTurns(for owner: LiveVoiceOwner, features: Set<String>, connections: WorkspaceConnectionStore,
                            authority: WorkspaceAuthority, chat: ChatModel) -> LiveVoiceSpokenTurns? {
        guard features.contains(LiveVoiceSpokenTurns.feature) else { return nil }
        let journal = LiveVoiceSpokenTurns.shared(hostID: owner.hostID, agentID: owner.agentID, sessionID: owner.sessionID)
        journal.send = { [weak connections] voiceID, lines in
            guard let connections, let current = connections.owner, current.authority == authority,
                  let workspace = connections.workspace,
                  workspace.voiceFeatures?.contains(LiveVoiceSpokenTurns.feature) == true else { return .wait }
            do {
                _ = try await workspace.perform(.nativeVoiceTranscript, payload: [
                    "agentId": .string(owner.agentID), "sessionId": .string(owner.sessionID),
                    "voiceId": .string(voiceID), "items": .array(lines),
                ], owner: current)
                return .saved
            } catch WorkspaceClientError.rejected(let code, _) {
                // A running turn holds the chat; anything else it refused, it will refuse again.
                return code == "voice_chat_busy" || code == "context_changed" ? .wait : .refused
            } catch WorkspaceClientError.capacityExceeded {
                return .refused
            } catch {
                // Also "unavailable": right after a reconnect the features can be unknown for a moment,
                // and that is never "this computer can't save them".
                return .wait
            }
        }
        journal.onSaved = { [weak chat] in chat?.refreshFromHostSoon() }
        return journal
    }
}
