import Foundation
import SwiftUI
import UIKit

@MainActor
struct BighelpAppComposition {
    static let loadsProductionSessionRepositoryOnInit = true

    let workspaceConnectivity: BighelpWorkspaceConnectivity = .nativeOnly
    let usesDemoFixtures: Bool
    let appState: AppState
    let settings: SettingsStore
    let companion: CompanionStore
    let userIdentity: UserIdentityStore
    let agentDirectory: AgentDirectoryStore
    let agentRuntimeDefaults: any AgentRuntimeDefaultsClient
    let botModeRooms: BotModeRoomStore
    let demoHosts: DemoHosts
    let permissionCenter: PermissionCenter
    let managedNotificationFactory: BighelpManagedNotificationFactory
    let sessionCatalog: SessionCatalogStore
    let scheduledTasks: ScheduledTasksStore
    let personalities: PersonalityStore
    let skillsAndTools: SkillsAndToolsStore
    let hermesWorkspaces: HermesWorkspaceStore
    let projectGitClient: any ProjectGitClient
    let bighelpCardDataClient: any BighelpCardDataFetching
    let optionalReferences: OptionalReferenceServices
    let featureStore: ShellFeatureStore
    let subagentStreamAcceptanceFixture: SubagentStreamAcceptanceFixtureController?
    let newChatCoordinator: NewChatCoordinator
    let shortcutService: BighelpShortcutService
    let clearLocalCache: @MainActor () async -> Bool

    init(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        defaults: UserDefaults = .standard
    ) {
        let usesFixtures = arguments.contains("-disable-demo-delays")
            || arguments.contains("-use-demo-fixtures")
        bighelpCardDataClient = BighelpCardStaticDataClient()
        let timing: DemoFixtureTiming = .immediate
        let appState = AppState(home: .shared)
        #if DEBUG
        // A bighelp set up before the AI data agreement existed: tests forget the agreement.
        if arguments.contains("-test-forget-ai-data-agreement") { defaults.removeObject(forKey: AIDataConsent.key) }
        #endif
        let settings = SettingsStore(defaults: defaults)
        // Where the app opens, before anything is drawn. A link or an alert that opens the app
        // picks its own place after this.
        appState.home.land(on: settings.launchHomeLanding, view: settings.homeView)
        if usesFixtures, let index = arguments.firstIndex(of: "-initial-tab"),
           arguments.indices.contains(index + 1), let place = Self.initialPlace(arguments[index + 1]) {
            appState.home.tab = place.tab
            if let view = place.view { appState.home.view = view }
        }
        let companion = CompanionStore(defaults: defaults)
        #if DEBUG
        if usesFixtures, let index = arguments.firstIndex(of: "-test-companion-adventure"),
           arguments.indices.contains(index + 1) {
            companion.isAdventurous = arguments[index + 1] == "on"
        }
        if usesFixtures, let index = arguments.firstIndex(of: "-test-companion-scale"),
           arguments.indices.contains(index + 1), let scale = Double(arguments[index + 1]) {
            companion.sizeScale = scale
        }
        if usesFixtures, arguments.contains("-test-companion-enabled") { companion.isEnabled = true }
        if usesFixtures, arguments.contains("-test-companion-disabled") { companion.isEnabled = false }
        // "-test-agent-companion finance:octopus": one demo agent wears a creator look.
        // A catalog ID ("finance:bighelp-biggie") is a character as the creator saves it now.
        if usesFixtures, let index = arguments.firstIndex(of: "-test-agent-companion"),
           arguments.indices.contains(index + 1) {
            let parts = arguments[index + 1].split(separator: ":").map(String.init)
            let key = parts.count == 2
                ? CompanionStore.agentKey(agentScope: "fixture-account:fixture-host", agentID: parts[0]) : ""
            if parts.count == 2, let character = CompanionCharacter(id: parts[1]) {
                companion.setOverride(
                    CompanionAppearance(character: character, colorHex: "#E0457B", matchesTheme: false), for: key)
            } else if parts.count == 2, let entry = AvatarCatalog.bundled.avatars.first(where: { $0.id == parts[1] }) {
                companion.setOverride(
                    CompanionAppearance(colorHex: "#3F6FD8", matchesTheme: false, vibe: .bouncy,
                                        catalogAvatar: AvatarCatalogReference(entry)), for: key)
            }
        }
        // "-test-agent-pet finance:pip": one demo agent wears a petdex pet that plays its moves.
        if usesFixtures, let index = arguments.firstIndex(of: "-test-agent-pet"), arguments.indices.contains(index + 1) {
            let parts = arguments[index + 1].split(separator: ":").map(String.init)
            if parts.count == 2, let pet = PetdexFixtures.pets.first(where: { $0.slug == parts[1] }) {
                PetAvatarStore.shared.assign(pet, to: CompanionStore.agentKey(agentScope: "fixture-account:fixture-host",
                                                                               agentID: parts[0])) {
                    guard let sheet = PetdexFixtures.sheet(slug: pet.slug) else { throw PetdexError.invalidImage }
                    return sheet
                }
            }
        }
        #endif
        if usesFixtures, arguments.contains("-enable-project-changes") {
            settings.showProjectChanges = true
        }
        let acceptanceStorageID = BighelpRuntimeConfiguration.nativeAcceptanceStorageID(arguments: arguments)
        let baseDirectory = BighelpApplicationDataDirectories.active(
            fixtures: usesFixtures
        )
        let dataDirectory = acceptanceStorageID.map {
            baseDirectory.appending(path: "native-acceptance-" + $0.uuidString, directoryHint: .isDirectory)
        } ?? baseDirectory
        RetiredChatAppearance.removeSavedData(defaults: defaults, dataDirectory: baseDirectory)
        let protectedDataAvailability: any BighelpProtectedDataAvailabilityProviding = usesFixtures
            ? BighelpFixtureProtectedDataAvailability()
            : BighelpSystemProtectedDataAvailability()
        let hostRepositoryScope = BighelpHostRepositoryScope()
        if !usesFixtures {
            BighelpLinkAccountRetirement.run(defaults: defaults)
            try? BighelpMarketplaceRetirementMigration.run(
                dataDirectory: dataDirectory,
                defaults: defaults
            )
            BighelpHostCacheMigration.discardLegacyCachesForStartup(
                in: dataDirectory,
                defaults: defaults
            )
        }
        let agentRepository = DemoRepository<[AgentProfile]>(
            directory: dataDirectory,
            name: "agents",
            seed: usesFixtures
                ? DemoAgentDirectoryClient.fixtureProfiles
                : [],
            protectedDataAvailability: protectedDataAvailability,
            scopeID: usesFixtures ? nil : { hostRepositoryScope.hostID }
        )
        var initialAgentProfiles = Self.loadInitialAgentProfiles(
            usesFixtures: usesFixtures,
            repository: agentRepository
        )
        #if DEBUG && targetEnvironment(simulator)
        if usesFixtures, arguments.contains(AgentsAcceptanceFixture.launchArgument) {
            initialAgentProfiles = AgentsAcceptanceFixture.profiles
            do { try agentRepository.save(initialAgentProfiles) }
            catch { preconditionFailure("The synthetic Agents fixture could not be saved.") }
        }
        if usesFixtures, SimpleBotsDemoSections.isOn {
            for index in initialAgentProfiles.indices {
                initialAgentProfiles[index].placement = SimpleBotsDemoSections.placement(for: initialAgentProfiles[index].id)
            }
            try? agentRepository.save(initialAgentProfiles)
        }
        // "-test-agent-look travel:face" (or "travel:shape"): one demo agent wears a Hermes look, as
        // Hermes Desktop or the avatar designer saves it.
        if usesFixtures, let index = arguments.firstIndex(of: "-test-agent-look"), arguments.indices.contains(index + 1) {
            for pair in arguments[index + 1].split(separator: ",") {
                let parts = pair.split(separator: ":").map(String.init)
                guard parts.count == 2, let at = initialAgentProfiles.firstIndex(where: { $0.id == parts[0] }) else { continue }
                initialAgentProfiles[at].look = parts[1] == "shape"
                    ? AgentAvatarLook(style: .shape, shape: "hexagon", color: "hsl(150 68% 58%)")
                    : AgentAvatarLook(style: .face, shape: "blobatar:demo-face", color: nil)
            }
            try? agentRepository.save(initialAgentProfiles)
        }
        #endif
        let userIdentity = UserIdentityStore(
            defaults: defaults,
            avatarDirectory: dataDirectory.appending(path: "user-avatars", directoryHint: .isDirectory)
        )
        let hostSelectionChangeRelay = BighelpHostSelectionChangeRelay()
        let unavailable = NativeWorkspaceUnavailableClient()
        let unavailableCatalog = UnavailableAppCatalogClient()
        let optionalReferences = OptionalReferenceServices(
            configuration: nil // Legacy account cleanup only; provider features are retired.
        )
        let skillsAndToolsClient: any HermesSkillsAndToolsCatalogClient = usesFixtures
            ? FixtureSkillsAndToolsClient()
            : unavailable
        let hermesWorkspaceClient: any HermesWorkspaceCatalogClient = usesFixtures
            ? FixtureHermesWorkspaceClient()
            : unavailableCatalog
        let skillsAndTools = SkillsAndToolsStore(client: skillsAndToolsClient)
        let hermesWorkspaces = HermesWorkspaceStore(client: hermesWorkspaceClient)
        let projectGitClient: any ProjectGitClient = usesFixtures
            ? FixtureProjectGitClient(
                usesMarkdownPreview: arguments.contains("-use-project-changes-markdown-fixture"),
                isNonRepository: arguments.contains("-use-project-changes-non-repository-fixture")
            )
            : unavailable
        let runtimeDefaultsBase: any AgentRuntimeDefaultsClient = usesFixtures
            ? FixtureAgentRuntimeDefaultsClient()
            : unavailableCatalog
        let cachedAgentRuntimeDefaults = CachedAgentRuntimeDefaultsClient(
            base: runtimeDefaultsBase,
            connectionIdentity: usesFixtures ? "fixtures" : "no-native-workspace",
            connectionGeneration: { 0 }
        )
        let agentRuntimeDefaults: any AgentRuntimeDefaultsClient = cachedAgentRuntimeDefaults
        var agentClient: any AgentDirectoryClient = usesFixtures
            ? DemoAgentDirectoryClient(repository: agentRepository)
            : unavailableCatalog
        #if DEBUG
        if usesFixtures, let scenario = HostRuntimePreviewClient.scenario(arguments: arguments) {
            if scenario != .restart {
                agentClient = HostRuntimeAgentPreviewClient(isCapabilityMissing: scenario == .gatewayOutdated)
            }
            if arguments.contains("-host-diagnostics-empty-agents") { initialAgentProfiles = [] }
        }
        #endif
        let agentDirectory = AgentDirectoryStore(
            client: agentClient,
            defaults: defaults,
            profiles: initialAgentProfiles,
            avatarDirectory: usesFixtures ? agentRepository.avatarsDirectory : nil,
            avatarDirectoryProvider: usesFixtures ? nil : {
                try? agentRepository.scopedAvatarsDirectory()
            },
            currentHostID: { hostRepositoryScope.hostID }
        )
        let usesOverflowStatusRailFixture = usesFixtures
            && arguments.contains("-use-overflow-status-rail-fixture")
        var initialSessions = AppFixtureSetup.sessions(arguments: arguments, usesFixtures: usesFixtures)
        #if DEBUG
        let homeWorkFixture: HomeWorkAcceptanceFixture? = usesFixtures && arguments.contains("-test-home-work")
            ? HomeWorkAcceptanceFixture(expires: arguments.contains("-test-home-work-expiry")) : nil
        if homeWorkFixture != nil { initialSessions = HomeWorkAcceptanceFixture.records }
        #endif
        let sessionClient: any SessionCatalogClient = usesFixtures
            ? DemoSessionCatalogClient(records: initialSessions)
            : UnavailableAppSessionCatalogClient()
        let sessionRepository = SessionContentRepository(
            directory: dataDirectory,
            name: "sessions",
            seed: usesFixtures ? DemoSessionCatalogClient.fixtureRecords : [],
            protectedDataAvailability: protectedDataAvailability,
            scopeID: usesFixtures ? nil : { hostRepositoryScope.hostID }
        )
        let forkClient: any SessionForkClient = usesFixtures
            ? LocalSessionForkClient()
            : unavailable
        let sessionCatalog = SessionCatalogStore(
            client: sessionClient,
            records: initialSessions,
            repository: { () -> (any SessionCatalogRepository)? in
                #if DEBUG
                if usesFixtures, arguments.contains("-test-tool-stream") || arguments.contains("-test-idle-replay") {
                    return DemoRepository<[SessionRecord]>(
                        directory: FileManager.default.temporaryDirectory.appendingPathComponent("tool-stream-\(UUID().uuidString)", isDirectory: true),
                        name: "sessions", seed: initialSessions,
                        protectedDataAvailability: protectedDataAvailability
                    )
                }
                #endif
                if usesFixtures, arguments.contains("-preview-ui-v3") { return nil }
                if arguments.contains("-start-chat-mid-session") { return nil }
                #if DEBUG
                if arguments.contains("-demo-collaboration") || arguments.contains("-test-session-model")
                    || arguments.contains("-test-session-organization") || arguments.contains("-test-home-work")
                    || arguments.contains(AppStoreScreenshotFixture.launchArgument) { return nil }
                #endif
                return sessionRepository
            }(),
            loadsRepositoryOnInit: Self.loadsProductionSessionRepositoryOnInit,
            forkClient: forkClient,
            defaults: defaults,
            currentHostID: { hostRepositoryScope.hostID },
            defaultActivityVisibility: { settings.chatActivityVisibility }
        )
        let botModeRepository = DemoRepository<[BotModeRoom]>(
            directory: dataDirectory,
            name: BotModeRoomCacheSchema.repositoryName,
            seed: [],
            protectedDataAvailability: protectedDataAvailability,
            migrations: BotModeRoomCacheSchema.migrations,
            scopeID: usesFixtures ? nil : { hostRepositoryScope.hostID },
            currentSchemaVersion: BotModeRoomCacheSchema.currentVersion
        )
        let botModeRooms = BotModeRoomStore(
            client: usesFixtures
                ? BotModeFixtureClient()
                : unavailable,
            repository: botModeRepository,
            executionEnabled: usesFixtures
        )
        #if DEBUG && targetEnvironment(simulator)
        if usesFixtures,
           arguments.contains(AgentsAcceptanceFixture.launchArgument) || arguments.contains("-preview-agent-groups")
            || arguments.contains(AppStoreScreenshotFixture.launchArgument)
            || arguments.contains(BotModeCatalogFixtureClient.createsGroupsArgument) {
            botModeRooms.configureNativeClient(BotModeCatalogFixtureClient(
                previewsExistingGroup: arguments.contains("-preview-agent-groups"),
                showsStoreScreenshots: arguments.contains(AppStoreScreenshotFixture.launchArgument),
                createsGroups: arguments.contains(BotModeCatalogFixtureClient.createsGroupsArgument)
            ))
            if arguments.contains(BotModeActivityFixtureClient.launchArgument) {
                botModeRooms.configureNativeActivityClient(BotModeActivityFixtureClient())
            }
        }
        if usesFixtures, arguments.contains(GroupSettingsDemoClient.launchArgument) {
            botModeRooms.configureNativeClient(GroupSettingsDemoClient(
                refusesSettings: arguments.contains(GroupSettingsDemoClient.refusesSettingsArgument)
            ))
        }
        if usesFixtures, arguments.contains(TeamCallDemoGroupsClient.launchArgument) {
            botModeRooms.configureNativeClient(TeamCallDemoGroupsClient(
                losesFirstStop: arguments.contains(TeamCallDemoGroupsClient.losesFirstStopArgument)
            ))
        }
        // A real host's runtime reads its group chats, and what it can do with them, at connect. A demo
        // with group chats has no runtime, so it reads them now: the Bots view and New chat list them
        // from the start.
        if usesFixtures, botModeRooms.usesNativeRooms { Task { await botModeRooms.refreshNativeRoomCatalog() } }
        #endif
        do {
            try BotModeRoomLoadingPolicy.load(botModeRooms, for: .startup)
        } catch {
            // Startup never probes optional Bot Mode persistence. Explicit Bot
            // Mode entry owns its recoverable error state.
        }
        #if DEBUG
        let fixtureTasks = arguments.contains(AppStoreScreenshotFixture.launchArgument)
            ? AppStoreScreenshotFixture.tasks : ScheduledTasksFixtureClient.defaultTasks
        #else
        let fixtureTasks = ScheduledTasksFixtureClient.defaultTasks
        #endif
        let scheduledTasks = ScheduledTasksStore(
            client: usesFixtures
                ? ScheduledTasksFixtureClient(tasks: fixtureTasks)
                : unavailableCatalog,
            initialAgentID: agentDirectory.resolvedAgent(explicitID: nil)?.id
        )
        let demoHosts = DemoHosts(
            hosts: !usesFixtures ? [] : arguments.contains("-use-multi-host-fixtures") ? DemoHosts.several : DemoHosts.standard,
            onSelectedHostChange: { hostSelectionChangeRelay.send($0) }
        )
        let appleDeviceTools = AppleDeviceToolService()
        let deviceToolEnvironment = DeviceToolEnvironment(
            settings: settings, defaults: defaults, dataDirectory: dataDirectory, usesFixtures: usesFixtures)
        let deviceToolRouter = DeviceToolRouter(apple: appleDeviceTools, tools: [
            DeviceContactsTool.live(deviceToolEnvironment),
            DevicePhotosTool.live(deviceToolEnvironment),
            DeviceGeofenceTool.live(deviceToolEnvironment),
            DeviceAlarmsTool.live(deviceToolEnvironment),
            DeviceMusicTool.live(deviceToolEnvironment),
            DeviceFocusTool.live(deviceToolEnvironment),
            DeviceShortcutsTool.live(deviceToolEnvironment),
        ])
        // Demo mode never asks iOS for real data. Location answers from a made-up place.
        let demoLocation = usesFixtures ? DeviceLocationTool(provider: DemoDeviceLocationProvider()) : nil
        // A voice call's rough place, only while Device access › Location is on (`LiveVoicePlace`).
        if usesFixtures {
            LiveVoicePlace.shared.provider = DemoDeviceLocationProvider()
        } else {
            LiveVoicePlace.shared.provider = LiveDeviceLocationProvider(accuracy: LiveVoicePlace.cityAccuracy)
            LiveVoicePlace.shared.lastKnown = { LiveVoicePlace.systemLastKnown() }
        }
        // Demo mode's connect cards (`-test-device-access-card`) turn switches on without asking iOS.
        let demoGrants = DemoDeviceGrants(on: usesFixtures && arguments.contains("-test-device-access-card"))
        let deviceToolPermissions = DeviceToolPermissions(
            status: { kind in
                if kind == .location, let demoLocation { return await demoLocation.status() }
                if let demo = demoGrants.status(kind) { return demo }
                return usesFixtures ? .unavailable : await deviceToolRouter.status(kind)
            },
            request: { kind in
                if kind == .location, let demoLocation { return await demoLocation.request() }
                if let demo = demoGrants.request(kind) { return demo }
                return usesFixtures ? .unavailable : await deviceToolRouter.request(kind)
            },
            isForeground: { UIApplication.shared.applicationState == .active },
            // Demo switches last only for the launch.
            readGrants: { usesFixtures ? [] : defaults.stringArray(forKey: $0) },
            writeGrants: { if !usesFixtures { defaults.set($1, forKey: $0) } },
            legacyGrants: {
                defaults.dictionaryRepresentation()
                    .filter { $0.key.hasPrefix(DeviceToolPermissions.legacyGrantsPrefix) }
                    .compactMap { $0.value as? [String] }
            },
            appearanceAllowed: defaults.object(forKey: DeviceToolPermissions.appearanceAllowedKey) == nil
                || defaults.bool(forKey: DeviceToolPermissions.appearanceAllowedKey),
            saveAppearanceAllowed: { if !usesFixtures { defaults.set($0, forKey: DeviceToolPermissions.appearanceAllowedKey) } },
            navigationAllowed: defaults.object(forKey: DeviceToolPermissions.navigationAllowedKey) == nil
                || defaults.bool(forKey: DeviceToolPermissions.navigationAllowedKey),
            saveNavigationAllowed: { if !usesFixtures { defaults.set($0, forKey: DeviceToolPermissions.navigationAllowedKey) } },
            healthSharingAgreed: !usesFixtures && defaults.bool(forKey: DeviceToolPermissions.healthSharingKey),
            saveHealthSharingAgreed: { if !usesFixtures { defaults.set($0, forKey: DeviceToolPermissions.healthSharingKey) } }
        )
        // Chats show the cards an agent's call to a tool that's off asks with.
        DeviceAccessCardStore.shared.permissions = deviceToolPermissions
        let appearanceTool = DeviceAppearanceTool(settings: settings)
        let navigationTool = DeviceNavigationTool(.init(
            nerdMode: { settings.nerdModeEnabled },
            botName: { DriveNavigator.shared.agent($0)?.name },
            open: { place, steps, bot, note, context in
                DriveNavigator.shared.open(place, steps: steps, bot: bot, note: note, agentID: context.agentID)
            }
        ))
        let deviceToolCoordinator = DeviceToolCoordinator(
            permissions: deviceToolPermissions,
            journal: DeviceToolFileJournal(url: dataDirectory.appending(path: "device-tool-outcomes-v1.json")),
            clock: { Int(Date().timeIntervalSince1970) },
            available: {
                !usesFixtures && DeviceToolHandoff.shared.isAppOpen(UIApplication.shared.applicationState)
                    && UIApplication.shared.isProtectedDataAvailable
            },
            execute: { operation, arguments, context, authorize in
                if DeviceAppearanceTool.operations.contains(operation) {
                    return try appearanceTool.execute(operation: operation, arguments: arguments, authorize: authorize)
                }
                if DeviceNavigationTool.operations.contains(operation) {
                    return try navigationTool.execute(
                        operation: operation, arguments: arguments, context: context, authorize: authorize)
                }
                return try await deviceToolRouter.execute(
                    operation: operation, arguments: arguments, context: context, authorize: authorize)
            }
        )
        let permissionCenter = PermissionCenter(deviceTools: deviceToolPermissions)
        LiveVoicePlace.shared.isAllowed = { [weak deviceToolPermissions] in
            deviceToolPermissions?.isUsable(.location) == true
        }
        // Music cards in chat show artwork and play only while Music is on in Device access.
        BighelpCardObjectAccess.musicEnabled = { [weak deviceToolPermissions] in
            deviceToolPermissions?.isEnabled(.music) == true
        }
        if let identifier = defaults.string(forKey: "loopdy.native-device-tools.device-id"),
           UUID(uuidString: identifier) != nil {
            permissionCenter.nativeDeviceID = identifier
        } else {
            defaults.set(permissionCenter.nativeDeviceID, forKey: "loopdy.native-device-tools.device-id")
        }
        if !usesFixtures {
            permissionCenter.nativeDeviceToolHandler = { request, owner, isCurrent in
                await deviceToolCoordinator.handle(request, owner: owner, isCurrent: isCurrent)
            }
        }
        #if DEBUG
        if usesFixtures {
            permissionCenter.demoAppearanceCall = DeviceAppearanceFixture(
                launchArguments: arguments, permissions: deviceToolPermissions, tool: appearanceTool)
            permissionCenter.demoAccessCall = DeviceAccessCardFixture(
                launchArguments: arguments, permissions: deviceToolPermissions,
                report: { [weak permissionCenter] in permissionCenter?.nativeDeviceToolStatus = $0 })
        }
        #endif
        managedNotificationFactory = BighelpManagedNotificationFactory(
            permissions: permissionCenter, isFixture: usesFixtures)
        let personalities = PersonalityStore(
            client: usesFixtures
                ? FixturePersonalityClient()
                : unavailable
        )
        #if DEBUG
        let clarificationFixture: ClarificationFallbackFixture? = usesFixtures
            && arguments.contains("-test-clarification-fallback")
            ? ClarificationFallbackFixture(
                expired: arguments.contains("-test-clarification-expired"),
                failNextSend: arguments.contains("-test-clarification-failure")
            ) : nil
        #endif
        let conversationClient: ((SessionRecord, AgentProfile?) -> any ConversationClient)? = usesFixtures
            ? { session, agent in
                #if DEBUG
                if let clarificationFixture { return clarificationFixture }
                if arguments.contains("-test-canvas-stream") || arguments.contains("-test-tool-stream")
                    || arguments.contains("-test-first-answer")
                    || arguments.contains("-test-silent-reply") || arguments.contains("-test-table-reply")
                    || arguments.contains("-test-voice-steps") || arguments.contains("-test-music-card-reply") {
                    return CanvasStreamingFixtureClient(senderID: session.agentIDs.first ?? "default")
                }
                #endif
                let agentID = session.agentIDs.first ?? "default"
                #if DEBUG
                if session.id == "demo-finance", arguments.contains("-test-live-reasoning-card") {
                    return MidSessionConversationFixtureClient(
                        canonicalAgentID: agentID,
                        agentDisplayName: agent?.name ?? "Assistant",
                        agentAvatarFileName: agent?.avatarFileName
                    )
                }
                #endif
                if session.id == "demo-finance-mid-session" {
                    return MidSessionConversationFixtureClient(
                        canonicalAgentID: agentID,
                        agentDisplayName: agent?.name ?? "Assistant",
                        agentAvatarFileName: agent?.avatarFileName
                    )
                }
                let client = ConversationFixtureClient(
                    canonicalAgentID: agentID,
                    agentDisplayName: agent?.name ?? "Assistant",
                    agentAvatarFileName: agent?.avatarFileName
                )
                if arguments.contains("-test-agent-talk") || arguments.contains("-test-other-process-run") {
                    client.agentTalk = DemoAgentTalkReader()
                }
                return client
            }
            : { _, _ in unavailable }
        var dashboardSource: any DashboardDataSource = usesFixtures ? DashboardFixtureSource() : unavailable
        #if DEBUG
        if let clarificationFixture { dashboardSource = clarificationFixture }
        if let homeWorkFixture { dashboardSource = homeWorkFixture }
        #endif
        // Demo chats keep their drafts in memory, like the rest of a demo run.
        let draftRepository: DemoRepository<[String: ChatDraftJournal.Entry]>? = usesFixtures
            ? nil : DemoRepository<[String: ChatDraftJournal.Entry]>(
            directory: dataDirectory, name: "chat-drafts", seed: [:],
            protectedDataAvailability: protectedDataAvailability, scopeID: { hostRepositoryScope.hostID }
        )
        let featureStore = ShellFeatureStore(
            timing: timing,
            catalog: sessionCatalog,
            draftJournal: ChatDraftJournal(repository: draftRepository),
            agents: agentDirectory,
            agentRuntimeDefaults: agentRuntimeDefaults,
            botModeRooms: botModeRooms,
            userIdentity: userIdentity,
            scheduledTasks: scheduledTasks,
            dashboardSource: dashboardSource,
            dashboardVerifiedConnectionGeneration: { usesFixtures ? 0 : nil },
            conversationClient: conversationClient,
            voiceClient: usesFixtures ? nil : { _, _ in unavailable },
            voiceInputLevelSource: usesFixtures
                ? Self.demoVoiceInputLevelSource(arguments: arguments)
                : { AVAudioEngineVoiceInputLevelSource() },
            voiceHoldMusicEnabled: { settings.voiceHoldMusicEnabled },
            sessionControlMessaging: usesFixtures
                ? DemoSessionControlMessaging(reasoning: arguments.contains("-test-session-reasoning-high")
                    ? ["demo-finance": "high"]
                    : [:], defaults: agentRuntimeDefaults)
                : nil,
            slashCommandCatalogClient: usesFixtures
                ? FixtureSlashCommandCatalogClient()
                : nil,
            generatedMediaResolver: nil,
            recentModelHistory: RecentModelHistoryStore(
                defaults: defaults,
                scopeID: { usesFixtures ? "demo-models" : nil }
            ),
            midSessionBehavior: { settings.midSessionChatBehavior }
        )
        #if DEBUG
        if usesFixtures { featureStore.teamCallServices = TeamCallDemoServices() }
        #endif
        #if DEBUG
        if usesFixtures, arguments.contains("-test-live-voice") {
            let keepsReport = arguments.contains(DemoLiveVoiceReportCall.launchArgument)
            featureStore.configureLiveVoiceFactory { session, agent, _ in
                let owner = LiveVoiceOwner(hostID: "fixture-host", authorizationID: "inert-ui-fixture",
                    agentID: session.agentIDs.first ?? "fixture-agent", sessionID: session.id)
                if keepsReport {
                    return .success(DemoLiveVoiceReportCall.model(owner: owner, agentName: agent?.name ?? "Bighelp"))
                }
                let control = LiveVoiceControlClient(owner: owner, operation: { _, _ in
                    // Never reaches the peer, microphone, network or provider.
                    throw LiveVoiceControlError.unavailable
                }, isOwnerCurrent: { $0 == owner })
                return .success(LiveVoiceModel(agentName: agent?.name ?? "Bighelp", client: control,
                    makePeer: { BighelpRealtimeAudioPeer(captureEnabled: false) }))
            }
        }
        // `-test-live-voice-unavailable <reason>`: live voice can't start, for that reason (`pluginNotLoaded`).
        if usesFixtures, let index = arguments.firstIndex(of: "-test-live-voice-unavailable") {
            let reason = arguments.indices.contains(index + 1)
                ? LiveVoiceUnavailable(rawValue: arguments[index + 1]) : nil
            featureStore.configureLiveVoiceFactory { _, _, _ in .failure(reason ?? .pluginNotLoaded) }
        }
        #endif
        if usesOverflowStatusRailFixture {
            featureStore.acceptExternal(
                [
                    TimelineItem(
                        id: "fixture-status-rail-goal",
                        role: .human,
                        sender: .user(snapshot: .init(name: "You")),
                        content: .message("/goal Verify the overflowing session status rail"),
                        metadata: .init(delivery: "Delivered")
                    ),
                ],
                conversationID: "demo-finance"
            )
            featureStore.acceptSessionTodos(
                SessionTodoSnapshot(
                    sessionID: "demo-finance",
                    revision: 1,
                    todos: [
                        ChatTaskItem(
                            id: "fixture-status-rail-task",
                            content: "Verify horizontal overflow",
                            status: .inProgress
                        ),
                    ],
                    updatedAt: 1
                )
            )
            featureStore.acceptSessionSubagents(
                SessionSubagentRosterSnapshot(
                    sessionID: "demo-finance",
                    subagents: [
                        SessionSubagentSnapshot(
                            id: "fixture-status-rail-subagent",
                            sessionID: "fixture-status-rail-child",
                            parentID: "demo-finance",
                            role: "Verifier",
                            goal: "Exercise horizontal status rail scrolling",
                            startedAt: 1
                        ),
                    ],
                    updatedAt: 1
                )
            )
        }
        #if DEBUG
        if usesFixtures, arguments.contains("-test-v3-session-status") {
            featureStore.acceptSessionGoal(.init(sessionID: "demo-finance", storedSessionID: "demo-finance",
                status: .active, summary: "Finish the current plan", updatedAt: 1))
            featureStore.acceptSessionTodos(.init(sessionID: "demo-finance", revision: 1, todos: [
                .init(id: "review", content: "Review the current plan", status: .completed),
                .init(id: "refine", content: "Refine the controls", status: .inProgress),
                .init(id: "verify", content: "Verify the result", status: .pending),
                .init(id: "discard", content: "Discard the old layout", status: .cancelled)
            ], updatedAt: 1))
        }
        #endif
        #if DEBUG
        homeWorkFixture?.attach(catalog: sessionCatalog, featureStore: featureStore)
        #endif
        BighelpProactiveNotificationOpenCenter.shared.install {
            [weak appState] open in
            if let sessionID = open.sessionID, !sessionID.isEmpty {
                BighelpExternalSessionOpenCenter.shared.request(catalogSessionID: sessionID)
                return
            }
            // The request is the whole app's (`HomeSelection`): the shell on screen reads the
            // computer in use's `AppState`, not this one, and still sees it.
            appState?.openNeedsYou()
        }
        #if DEBUG
        // A tapped scheduled task alert handed over the way a real managed alert is
        // (`BighelpManagedNotificationComposition`), covering a specific run ("job"/"run"),
        // an older run ("older-run"), a pruned run ("missing-run"), or a removed task ("gone").
        if usesFixtures, let index = arguments.firstIndex(of: "-test-scheduled-alert-tap"),
           arguments.indices.contains(index + 1) {
            let mode = arguments[index + 1]
            switch mode {
            case "job", "run":
                BighelpExternalSessionOpenCenter.shared.requestScheduledRun(
                    profileID: "finance",
                    eventID: nil,
                    eventType: "scheduled.completed",
                    sessionReference: ManagedNotificationValidation.sessionReference(
                        profile: "finance", session: BighelpScheduledAlertLinks.jobPrefix + "task-finance-brief"),
                    knownRunID: ScheduledTasksFixtureClient.latestFinanceRunID,
                    knownTaskID: "task-finance-brief",
                    fallbackPreview: "S&P 500 futures +0.4%, 10Y yield 4.21%, two earnings watch items."
                )
            case "older-run":
                BighelpExternalSessionOpenCenter.shared.requestScheduledRun(
                    profileID: "finance",
                    eventID: nil,
                    eventType: "scheduled.completed",
                    sessionReference: ManagedNotificationValidation.sessionReference(
                        profile: "finance", session: BighelpScheduledAlertLinks.jobPrefix + "task-finance-brief"),
                    knownRunID: ScheduledTasksFixtureClient.olderFinanceRunID,
                    knownTaskID: "task-finance-brief",
                    fallbackPreview: "S&P 500 closed flat (-0.1%), CPI print came in at 2.8% YoY."
                )
            case "missing-run":
                BighelpExternalSessionOpenCenter.shared.requestScheduledRun(
                    profileID: "finance",
                    eventID: nil,
                    eventType: "scheduled.completed",
                    sessionReference: ManagedNotificationValidation.sessionReference(
                        profile: "finance", session: BighelpScheduledAlertLinks.jobPrefix + "task-finance-brief"),
                    knownRunID: "cron_task-finance-brief_pruned",
                    knownTaskID: "task-finance-brief",
                    fallbackPreview: "Archived brief summary: Treasury yields edged lower."
                )
            default:
                BighelpExternalSessionOpenCenter.shared.requestScheduledRun(
                    profileID: "finance",
                    eventID: nil,
                    eventType: "scheduled.completed",
                    sessionReference: ManagedNotificationValidation.sessionReference(
                        profile: "finance", session: BighelpScheduledAlertLinks.jobPrefix + "removed-job"),
                    knownRunID: nil,
                    knownTaskID: nil,
                    unavailableReason: "This notification's specific run is no longer available on your computer."
                )
            }
        }
        #endif
        #if DEBUG
        if usesFixtures, arguments.contains("-test-idle-replay") {
            IdleReplayAcceptanceFixture.start(features: featureStore, catalog: sessionCatalog)
        }
        #endif
        let subagentStreamAcceptanceFixture: SubagentStreamAcceptanceFixtureController?
        if usesFixtures,
           arguments.contains(SubagentStreamAcceptanceFixtureController.launchArgument) {
            let controller = SubagentStreamAcceptanceFixtureController(
                appState: appState,
                sessionCatalog: sessionCatalog,
                featureStore: featureStore
            )
            precondition(
                controller.installBeforePresentingParentRoute(),
                "The subagent stream acceptance fixture could not establish its production path."
            )
            subagentStreamAcceptanceFixture = controller
        } else {
            subagentStreamAcceptanceFixture = nil
        }
        #if DEBUG
        // Listens for XCTest's readings from launch (`ChatLoadSpeedUITests`).
        _ = ChatPerformanceRecorder.shared
        let startsLongChat = arguments.contains(LongChatPerformanceFixture.startArgument)
        #else
        let startsLongChat = false
        #endif
        if usesFixtures,
           subagentStreamAcceptanceFixture == nil,
           arguments.contains("-start-chat")
               || arguments.contains("-start-chat-mid-session")
               || arguments.contains("-start-long-transcript")
               || startsLongChat {
            let conversationID: String
            if startsLongChat {
                conversationID = "demo-long-chat-1"
            } else if arguments.contains("-start-long-transcript") {
                conversationID = "demo-long-transcript"
            } else if arguments.contains("-start-chat-mid-session") {
                conversationID = "demo-finance-mid-session"
            } else if arguments.contains("-demo-collaboration") {
                conversationID = "demo-collaboration"
            } else {
                conversationID = "demo-finance"
            }
            let route = AppRoute.chat(conversationID: conversationID)
            // The chat a demo opens at launch shows this run's fixture. The store starts from the copy
            // an earlier run saved, and a launch argument may have given this chat other content.
            if let fixture = initialSessions.first(where: { $0.id == conversationID }),
               sessionCatalog.session(id: conversationID) != fixture {
                var records = sessionCatalog.records
                if let index = records.firstIndex(where: { $0.id == conversationID }) {
                    records[index] = fixture
                } else {
                    records.append(fixture)
                }
                _ = sessionCatalog.adopt(records)
            }
            if featureStore.prepare(route) {
                appState.activateConversation(id: conversationID, source: .newChat)
            }
        } else if usesFixtures, subagentStreamAcceptanceFixture == nil {
            // A real host's runtime reads the chat list at connect. A demo's store starts from the copy
            // an earlier run saved, and the one home's lists only draw what it holds, so a demo that
            // opens on the home reads its chat list now. A chat opened at launch (above) reads it
            // itself as it loads; a read before that would leave that chat on the saved copy.
            Task { try? await sessionCatalog.load() }
        }

        self.appState = appState
        usesDemoFixtures = usesFixtures
        self.settings = settings
        self.companion = companion
        self.userIdentity = userIdentity
        self.agentDirectory = agentDirectory
        self.agentRuntimeDefaults = agentRuntimeDefaults
        self.botModeRooms = botModeRooms
        self.demoHosts = demoHosts
        self.permissionCenter = permissionCenter
        self.sessionCatalog = sessionCatalog
        self.scheduledTasks = scheduledTasks
        self.personalities = personalities
        self.skillsAndTools = skillsAndTools
        self.hermesWorkspaces = hermesWorkspaces
        self.projectGitClient = projectGitClient
        self.optionalReferences = optionalReferences
        self.featureStore = featureStore
        self.subagentStreamAcceptanceFixture = subagentStreamAcceptanceFixture
        let localCacheRefreshCoordinator = BighelpLocalCacheRefreshCoordinator(
            invalidateStaleWork: {},
            clearCurrentHostCache: {
                featureStore.resetForAccountBoundary()
                cachedAgentRuntimeDefaults.resetForAccountBoundary()
                botModeRooms.configureNativeClient(nil)
                botModeRooms.resetForAccountBoundary()
                scheduledTasks.resetForAccountBoundary()
                personalities.resetForAccountBoundary()
                skillsAndTools.resetForAccountBoundary()
                hermesWorkspaces.resetForAccountBoundary()
                agentDirectory.resetForHostChange()
                sessionCatalog.resetForAccountBoundary()
                try sessionRepository.save([])
                try botModeRepository.save([])
            },
            refreshAuthoritativeState: {
                do {
                    try await agentDirectory.load()
                    try await sessionCatalog.load(requireAuthoritativeRefresh: true)
                    await scheduledTasks.load()
                    await personalities.load()
                    let agentID = agentDirectory.resolvedAgent(explicitID: nil)?.id ?? "default"
                    await skillsAndTools.load(agentID: agentID)
                    await hermesWorkspaces.load(agentID: agentID)
                    await featureStore.dashboardModel.load()
                    return true
                } catch {
                    return false
                }
            }
        )
        clearLocalCache = {
            await localCacheRefreshCoordinator.clearAndRefresh()
        }
        // Only demo mode switches hosts here; real hosts live in BighelpHostRegistry.
        hostSelectionChangeRelay.willChange = { hostID in
            guard usesFixtures, demoHosts.selectedHostID == hostID else { return }
            featureStore.resetForAccountBoundary()
            sessionCatalog.resetForAccountBoundary()
            appState.resetForHostBoundary()
            hostRepositoryScope.hostID = hostID
            agentDirectory.restoreCachedProfilesForHostSwitch((try? agentRepository.load()) ?? [])
            sessionCatalog.restoreRepositoryCacheForHostSwitch()
        }
        let newChatCoordinator = NewChatCoordinator(
            appState: appState,
            agents: agentDirectory,
            catalog: sessionCatalog,
            hermesWorkspaces: hermesWorkspaces,
            prepare: { route in featureStore.prepareNewChat(route) }
        )
        self.newChatCoordinator = newChatCoordinator
        shortcutService = BighelpShortcutService(
            appState: appState,
            agents: agentDirectory,
            runtimeDefaults: agentRuntimeDefaults,
            catalog: sessionCatalog,
            featureStore: featureStore,
            newChatCoordinator: newChatCoordinator,
            botModeRooms: botModeRooms,
            prepareConnection: {
                guard usesFixtures else { throw BighelpShortcutServiceError.connectionUnavailable }
            }
        )
    }

    /// Demo voice hears nothing, or (`-test-voice-partial`) a sentence in progress.
    static func demoVoiceInputLevelSource(arguments: [String]) -> () -> any VoiceInputLevelSource {
        #if DEBUG
        if arguments.contains(ScriptedVoiceInputLevelSource.launchArgument) {
            return { ScriptedVoiceInputLevelSource() }
        }
        #endif
        return { SilentVoiceInputLevelSource() }
    }

    /// `-initial-tab` in demo runs: one of the three places, or a screen of the old shell by the
    /// place that holds it now.
    static func initialPlace(_ name: String) -> (tab: HomeTab, view: HomeConversationsView?)? {
        if let tab = HomeTab(rawValue: name) { return (tab, nil) }
        switch name {
        case "bots", "agents": return (.conversations, .bots)
        case "chats", "sessions", "sessionList": return (.conversations, .chats)
        case "feed", "ideas", "goals": return (.today, nil)
        case "projects", "kanban", "workflows", "scheduledTasks", "code": return (.work, nil)
        default: return nil
        }
    }

    static func initialAgentProfiles(
        usesFixtures: Bool,
        cachedAgentProfiles: [AgentProfile]
    ) -> [AgentProfile] {
        guard !usesFixtures else { return DemoAgentDirectoryClient.fixtureProfiles }
        let canonicalProfiles = cachedAgentProfiles.filter { $0 != .bighelpLinkDefault }
        return canonicalProfiles
    }

    static func loadInitialAgentProfiles(
        usesFixtures: Bool,
        repository: DemoRepository<[AgentProfile]>
    ) -> [AgentProfile] {
        initialAgentProfiles(
            usesFixtures: usesFixtures,
            cachedAgentProfiles: (try? repository.load()) ?? []
        )
    }
}

enum BighelpApplicationDataDirectories {
    static func active(
        fixtures: Bool,
        applicationSupport: URL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0],
        processIdentifier: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> URL {
        if fixtures {
            return applicationSupport.appending(
                path: "LoopdyDemo-\(processIdentifier)",
                directoryHint: .isDirectory
            )
        }
        return applicationSupport.appending(
            path: "Loopdy",
            directoryHint: .isDirectory
        )
    }
}
