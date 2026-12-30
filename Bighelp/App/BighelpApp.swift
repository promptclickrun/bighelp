import AppIntents
import SwiftUI
import UserNotifications
import UIKit

@main
@MainActor
struct BighelpApp: App {
    @UIApplicationDelegateAdaptor(BighelpLinkApplicationDelegate.self)
    private var applicationDelegate

    @State private var hostRegistry: BighelpHostRegistry
    /// Every agent on every host, for the all-hosts view.
    @State private var fleet: FleetStore
    @State private var workspaceConnections: WorkspaceConnectionStore
    @State private var nativeWorkspaces: NativeWorkspaceSelectionStore
    @State private var notificationComposition: BighelpManagedNotificationComposition
    @State private var appState: AppState
    @State private var settings: SettingsStore
    @State private var companion: CompanionStore
    @State private var agentIsland = AgentIslandModel()
    @State private var userIdentity: UserIdentityStore
    @State private var agentDirectory: AgentDirectoryStore
    private let agentRuntimeDefaults: any AgentRuntimeDefaultsClient
    @State private var botModeRooms: BotModeRoomStore
    @State private var demoHosts: DemoHosts
    @State private var permissionCenter: PermissionCenter
    @State private var sessionCatalog: SessionCatalogStore
    @State private var personalities: PersonalityStore
    @State private var skillsAndTools: SkillsAndToolsStore
    @State private var hermesWorkspaces: HermesWorkspaceStore
    private let projectGitClient: any ProjectGitClient
    private let optionalReferences: OptionalReferenceServices
    private let bighelpCardDataClient: any BighelpCardDataFetching
    private let cardCatalogFixtureURL: URL?
    private let cardCatalogInstalledVersions: [String: Int]
    @State private var featureStore: ShellFeatureStore
    private let subagentStreamAcceptanceFixture: SubagentStreamAcceptanceFixtureController?
    #if os(iOS) && !targetEnvironment(macCatalyst)
    private let watchRelay: WatchRelay
    #endif
    @State private var newChatCoordinator: NewChatCoordinator
    private let shortcutService: BighelpShortcutService
    @State private var reflectiveVisionCamera: ReflectiveVisionCamera
    @State private var sideMenu = BighelpSideMenu()
    @State private var splitColumn = BighelpSplitColumn()
    @State private var providerLogoStore: ProviderLogoStore?
    #if os(visionOS)
    @State private var spatialAvatar: SpatialAvatarModel
    #endif
    private let usesDemoFixtures: Bool
    private let clearLocalCache: @MainActor () async -> Bool
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let arguments = ProcessInfo.processInfo.arguments
        BighelpPullToRefreshMetrics.hideSystemSpinner()
        #if DEBUG && targetEnvironment(simulator)
        // Reset preferences once per UI test, while retaining them across that
        // test's process relaunches. Launch-argument overrides remain intact.
        if arguments.contains("-use-demo-fixtures")
            || arguments.contains("-disable-demo-delays")
            || arguments.contains("-force-signed-out-onboarding")
            || arguments.contains("-native-workspace-acceptance") {
            if let token = ProcessInfo.processInfo.environment["BIGHELP_UI_TEST_RUN_ID"],
               UUID(uuidString: token) != nil,
               let domain = Bundle.main.bundleIdentifier {
                let defaults = UserDefaults.standard
                let marker = "loopdy.ui-tests.last-run-id"
                if defaults.string(forKey: marker) != token {
                    defaults.removePersistentDomain(forName: domain)
                    defaults.set(token, forKey: marker)
                }
            }
        }
        #endif
        let composition = BighelpAppComposition()
        #if DEBUG
        if arguments.contains("-use-demo-fixtures") {
            LinkPreviewStore.shared = LinkPreviewStore(loader: .fixture, directory: nil)
        }
        #endif
        var usesRemoteProviderLogos = !arguments.contains("-use-demo-fixtures")
            && !arguments.contains("-disable-demo-delays")
            && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        #if DEBUG
        if arguments.contains("-enable-provider-logo-updates") {
            usesRemoteProviderLogos = true
        }
        #endif
        _providerLogoStore = State(initialValue: usesRemoteProviderLogos ? ProviderLogoStore.makeLive() : nil)
        if arguments.contains("-show-card-catalog"), arguments.contains("-use-card-catalog-fixture") {
            cardCatalogFixtureURL = Bundle.main.url(
                forResource: "card-catalog-index",
                withExtension: "json",
                subdirectory: "Fixtures"
            ) ?? Bundle.main.url(forResource: "card-catalog-index", withExtension: "json")
        } else {
            cardCatalogFixtureURL = nil
        }
        if let flagIndex = arguments.firstIndex(of: "-card-catalog-installed-version"),
           arguments.indices.contains(flagIndex + 1),
           let version = Int(arguments[flagIndex + 1]) {
            cardCatalogInstalledVersions = ["weather-brief": version]
        } else {
            cardCatalogInstalledVersions = [:]
        }
        _appState = State(initialValue: composition.appState)
        _settings = State(initialValue: composition.settings)
        _companion = State(initialValue: composition.companion)
        _userIdentity = State(initialValue: composition.userIdentity)
        _agentDirectory = State(initialValue: composition.agentDirectory)
        agentRuntimeDefaults = composition.agentRuntimeDefaults
        _botModeRooms = State(initialValue: composition.botModeRooms)
        let hostRegistry = DirectHermesApplicationFactory.makeRegistry()
        hostRegistry.useIndependentWorkspace()
        _hostRegistry = State(initialValue: hostRegistry)
        var fleet = FleetStore(reader: RegistryFleetReader(registry: hostRegistry))
        var peerHosts: any HermesBotModePeerHosts = RegistryRoomPeerHosts(registry: hostRegistry, fleet: fleet)
        #if DEBUG
        // Real-host UI tests add real hosts to the demo shell; they read those.
        if arguments.contains("-use-demo-fixtures"), !arguments.contains("-test-no-configured-hosts") {
            fleet = FleetStore(reader: FleetFixtureReader(), directory: FileManager.default.temporaryDirectory
                .appending(path: "bighelp-fleet-demo-\(ProcessInfo.processInfo.processIdentifier)"))
            if SimpleBotsDemoSections.isOn { SimpleBotsDemoSections.seed(fleet) }
            peerHosts = DemoRoomPeerHosts(fleet: fleet)
        }
        #endif
        // One way to the person's other computers, for every computer's group chats.
        composition.botModeRooms.peerHosts = peerHosts
        _fleet = State(initialValue: fleet)
        let connections = WorkspaceConnectionStore(hosts: hostRegistry)
        _workspaceConnections = State(initialValue: connections)
        let nativeWorkspaces = composition.makeNativeWorkspaceSelection(connections: connections, peerHosts: peerHosts)
        _nativeWorkspaces = State(initialValue: nativeWorkspaces)
        // Demo runs without a real host use the demo stores, as the shell does.
        let usesDemoWorkspace = arguments.contains("-use-demo-fixtures") || arguments.contains("-disable-demo-delays")
        // My Templates: the computer in use, for every template picker.
        MyTemplatesStore.shared.connection = {
            if usesDemoWorkspace, !connections.isDirectSelected { return ("demo", DemoMyTemplatesClient.shared) }
            guard let owner = connections.owner else { return nil }
            return (owner.cacheScopeID, DirectHermesMyTemplatesClient(workspace: { connections.workspace }))
        }
        // Usage and crash numbers, unless this run is a test or demo (then nothing is made and nothing sent).
        Telemetry.bootstrap()
        TelemetryMetricKit.shared.start()
        TelemetryController.shared.visitHosts = usesDemoWorkspace
            ? DemoTelemetryHosts.shared.visitor
            : RegistryTelemetryHosts.visitor(registry: hostRegistry, connections: connections)
        // Photo drafts and Photo actions settings: the computer in use, and this phone's Contacts and
        // Calendar. The demo's own computer gets the demo's address book, which never asks iOS; a real
        // computer (also one added in demo mode) gets this phone's.
        let demoImageDraftWriter = usesDemoWorkspace ? ImageDraftWriter.demo(arguments: ProcessInfo.processInfo.arguments) : nil
        let liveImageDraftWriter = ImageDraftWriter(contacts: LiveImageDraftContacts(), calendar: LiveImageDraftCalendar())
        let demoHosts = composition.demoHosts
        // Drafts are kept per computer by the shell's own cache scope, the demo's too.
        let imageDraftsConnection: @MainActor () -> (scope: String, api: ImageDraftsAPI, isDemo: Bool)? = {
            if usesDemoWorkspace, !connections.isDirectSelected {
                let scope = (try? WorkspaceAuthority.fixture(id: demoHosts.selectedHostID ?? "demo"))?.cacheScopeID ?? "demo"
                return (scope, ImageDraftsAPI(client: DemoImageDraftsClient.shared), true)
            }
            guard let owner = connections.owner else { return nil }
            return (owner.cacheScopeID, ImageDraftsAPI(client: DirectHermesImageDraftsClient(workspace: { connections.workspace })),
                    false)
        }
        ImageDraftStore.shared.connection = {
            imageDraftsConnection().map { connection in
                (connection.scope, connection.api,
                 connection.isDemo ? demoImageDraftWriter ?? liveImageDraftWriter : liveImageDraftWriter)
            }
        }
        PhotoActionsSettingsStore.shared.connection = { imageDraftsConnection().map { ($0.scope, $0.api) } }
        PhotoActionsSettingsStore.shared.isOpenClaw = { connections.owner?.isOpenClaw == true }
        // Agents' apps: the computer in use, or the demo's sample apps.
        HTMLAppHost.connection = {
            if usesDemoWorkspace, !connections.isDirectSelected {
                let scope = (try? WorkspaceAuthority.fixture(id: demoHosts.selectedHostID ?? "demo"))?.cacheScopeID ?? "demo"
                return (scope, HTMLAppsAPI(client: DemoHTMLAppsClient.shared))
            }
            guard let owner = connections.owner else { return nil }
            return (owner.cacheScopeID, HTMLAppsAPI(client: DirectHermesHTMLAppsClient(workspace: { connections.workspace })))
        }
        BrowserPreviewHost.connection = {
            if usesDemoWorkspace, !connections.isDirectSelected {
                let scope = (try? WorkspaceAuthority.fixture(id: demoHosts.selectedHostID ?? "demo"))?.cacheScopeID ?? "demo"
                return (scope, DemoBrowserPreviewsClient.shared)
            }
            guard let owner = connections.owner else { return nil }
            return (owner.cacheScopeID, DirectHermesBrowserPreviewsClient(workspace: { connections.workspace }))
        }
        let demoAgents = composition.agentDirectory
        Self.startBotsAppState(registry: hostRegistry, connections: connections, fleet: fleet,
                               settings: composition.settings, companions: composition.companion,
                               demo: usesDemoWorkspace ? demoHosts : nil, liveAgents: {
            if let runtime = nativeWorkspaces.current { return (runtime.authority.cacheScopeID, runtime.agents) }
            guard usesDemoWorkspace, !connections.isDirectSelected,
                  let scope = (try? WorkspaceAuthority.fixture(id: demoHosts.selectedHostID ?? "demo"))?.cacheScopeID
            else { return nil }
            return (scope, demoAgents)
        })
        Self.wireSpaces(registry: hostRegistry, connections: connections, fleet: fleet,
                        nativeWorkspaces: nativeWorkspaces, demoHosts: demoHosts, demoAgents: demoAgents,
                        usesDemoWorkspace: usesDemoWorkspace)
        let nativeWorkspaceKey: @MainActor () -> BighelpShortcutWorkspaceKey? = {
            if usesDemoWorkspace, !connections.isDirectSelected { return nil }
            guard hostRegistry.connectionMode == .independent || connections.isDirectSelected else { return nil }
            return BighelpShortcutWorkspaceKey(
                hostID: hostRegistry.selectedHostID,
                registryGeneration: hostRegistry.generation,
                owner: connections.owner
            )
        }
        let matchesNativeWorkspaceKey: @MainActor (BighelpShortcutWorkspaceKey) -> Bool = { key in
            guard hostRegistry.connectionMode == .independent || connections.isDirectSelected,
                  hostRegistry.selectedHostID == key.hostID,
                  hostRegistry.generation == key.registryGeneration else { return false }
            guard let expectedOwner = key.owner else { return true }
            return connections.owner == expectedOwner
        }
        let resolveNativeWorkspace: @MainActor (BighelpShortcutWorkspaceKey, BighelpShortcutReadiness) async throws
            -> BighelpShortcutWorkspace? = { key, needs in
            guard matchesNativeWorkspaceKey(key) else {
                return nil
            }
            // Ready for what the caller needs, on the connection in use now. A caller that only starts a
            // chat goes on while the chat list and the other pages still load.
            let isReady: @MainActor () -> Bool = {
                guard let runtime = nativeWorkspaces.current, let owner = connections.owner else { return false }
                switch needs {
                case .chats: return runtime.chatsOwner == owner
                // A runtime suspended in the background still reports ready.
                case .everything: return runtime.isReady && !runtime.isSuspended
                }
            }
            if isReady(), let runtime = nativeWorkspaces.current, key.owner == nil || key.owner == connections.owner {
                return BighelpShortcutWorkspace(runtime: runtime)
            }

            await hostRegistry.selectedWorkspace?.reconnect()
            // After a Shortcut switches gateway the app is often connecting already, and
            // reconnect() returns at once then: wait for that connection, don't fail.
            let ready = try await BighelpShortcutConnectionWait.untilReady(.init(
                isWanted: { matchesNativeWorkspaceKey(key) },
                isConnecting: { hostRegistry.selectedWorkspace?.isConnecting == true },
                isConnected: { hostRegistry.selectedWorkspace?.isConnected == true },
                isReady: isReady,
                synchronize: { await nativeWorkspaces.synchronize() },
                readyDuringSetup: needs == .chats
            ))
            guard ready, let runtime = nativeWorkspaces.current else { return nil }
            return BighelpShortcutWorkspace(runtime: runtime)
        }
        // The host didn't answer: drop the dead socket and connect again.
        let reconnectHost: @MainActor () async -> Void = {
            guard let store = hostRegistry.selectedWorkspace else { return }
            await store.suspend()
            await store.reconnect()
            await nativeWorkspaces.synchronize()
        }
        composition.shortcutService.bindNativeWorkspace(
            key: nativeWorkspaceKey,
            resolve: resolveNativeWorkspace,
            reconnect: reconnectHost
        )
        composition.shortcutService.hostServices = Self.shortcutHostServices(connections: connections,
                                                                            arguments: arguments)
        // Photos' Save takes the agent's file from the computer in use, as chat does.
        DeviceToolServices.hostFileDownloader = { [weak connections] in
            guard let connections, let owner = connections.owner,
                  let workspace = connections.workspace else { return nil }
            return DirectHermesDeviceHostFiles(workspace: workspace, owner: owner)
        }
        // An arrival goes to the computer whose agent set the place, even if another is in use.
        DeviceGeofenceHostRouting.currentHostID = { [weak connections] in connections?.owner?.cacheScopeID }
        let gatewayShortcuts = composition.shortcutService
        DeviceGeofenceHostRouting.selectHost = { [weak hostRegistry] scopeID in
            guard let hostRegistry, let host = hostRegistry.hosts.first(where: {
                hostRegistry.workspace(for: $0).savedConnection?.workspaceAuthority?.cacheScopeID == scopeID
            }) else { return false }
            return (try? gatewayShortcuts.useGateway(host.id)) != nil
        }
        if !usesDemoWorkspace {
            composition.shortcutService.gatewayDirectory = RegistryShortcutGateways(
                registry: hostRegistry, fleet: fleet, liveAgents: { nativeWorkspaces.current?.agents.profiles ?? [] })
        }
        AppDependencyManager.shared.add(dependency: composition.shortcutService)
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if !usesDemoWorkspace {
            let shortcuts = composition.shortcutService
            let widgetFleet = fleet
            BighelpWidgetBackgroundRefresh.register {
                // Connects (or reconnects) to the computer in use, as a Shortcut does.
                guard (try? await shortcuts.connectedWorkspace()) != nil,
                      let runtime = nativeWorkspaces.current else { return }
                // The Bots and Pinned Agents widgets follow this computer's agents with no screen up.
                BighelpPinnedAgentsWidgetFeed.shared.attach(agents: runtime.agents, fleet: widgetFleet)
                BighelpBotsWidgetFeed.shared.attach(agents: runtime.agents, fleet: widgetFleet)
                await BighelpPinnedAgentsWidgetFeed.shared.refreshOtherComputers()
                // Chats and tasks load right after the agents; then the widgets get them at once.
                for _ in 0..<20 where !runtime.sessions.hasLoadedState && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                try? await Task.sleep(for: .seconds(2))
                runtime.publishWidgetsNow()
                // Usage widgets read their gateways themselves: this one over the connection just made,
                // with all its agents (before they're known, only the default agent's numbers come back).
                if runtime.agents.knowsProfiles {
                    await UsageWidgetPublisher.refresh(.live(connections: connections, agents: runtime.agents,
                                                             fleet: widgetFleet))
                }
                // The feeds write half a second after a change.
                try? await Task.sleep(for: .seconds(1))
            }
            BighelpSignInBackgroundRenewal.register(registry: hostRegistry)
        }
        #endif
        let notificationComposition = BighelpManagedNotificationComposition(
            factory: composition.managedNotificationFactory,
            registry: hostRegistry
        )
        _notificationComposition = State(initialValue: notificationComposition)
        Self.configureOutsideActions(composition.shortcutService, hostRegistry: hostRegistry,
                                     notifications: notificationComposition)
        Self.configurePendingShares(composition, connections: connections, usesDemoWorkspace: usesDemoWorkspace)

        let priorNativeEvent = hostRegistry.onNativeEvent
        hostRegistry.onNativeEvent = { [weak nativeWorkspaces, weak notificationComposition] host, event in
            priorNativeEvent?(host, event)
            nativeWorkspaces?.receive(host: host, event: event)
            BotScreenEventHub.shared.receive(hostID: host.id, event: event)
            Task { @MainActor [weak notificationComposition] in
                await notificationComposition?.receiveNativeEvent(host, event)
            }
        }
        hostRegistry.onServicesChanged = { [weak nativeWorkspaces] hostID in
            Task { @MainActor [weak nativeWorkspaces] in
                await nativeWorkspaces?.reloadAfterHostChange(hostID: hostID)
            }
        }
        _demoHosts = State(initialValue: composition.demoHosts)
        _permissionCenter = State(initialValue: composition.permissionCenter)
        _sessionCatalog = State(initialValue: composition.sessionCatalog)
        _personalities = State(initialValue: composition.personalities)
        _skillsAndTools = State(initialValue: composition.skillsAndTools)
        _hermesWorkspaces = State(initialValue: composition.hermesWorkspaces)
        projectGitClient = composition.projectGitClient
        optionalReferences = composition.optionalReferences
        bighelpCardDataClient = composition.bighelpCardDataClient
        _featureStore = State(initialValue: composition.featureStore)
        subagentStreamAcceptanceFixture = composition.subagentStreamAcceptanceFixture
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let watchRelay = Self.makeWatchRelay(composition, connections: connections, arguments: arguments)
        watchRelay.activate()
        self.watchRelay = watchRelay
        #endif
        #if os(iOS)
        Self.configureCarPlay(composition, hostRegistry: hostRegistry, arguments: arguments)
        #endif
        _newChatCoordinator = State(initialValue: composition.newChatCoordinator)
        shortcutService = composition.shortcutService
        #if DEBUG
        BighelpShortcutAskProbe.runIfRequested(composition.shortcutService)
        #if os(iOS) && !targetEnvironment(macCatalyst)
        IslandMomentPreview.runIfRequested()
        #endif
        #endif
        _reflectiveVisionCamera = State(initialValue: ReflectiveVisionCamera())
        usesDemoFixtures = composition.usesDemoFixtures
        clearLocalCache = composition.clearLocalCache
        #if os(visionOS)
        _spatialAvatar = State(initialValue: Self.makeSpatialAvatar(composition, arguments: arguments))
        BighelpVisionChrome.useReadableNavigationColors()
        #endif
    }

    /// Feed, Kanban and the host's name for Shortcuts, on the host in use;
    /// demo runs use the local fixtures.
    private static func shortcutHostServices(connections: WorkspaceConnectionStore,
                                             arguments: [String]) -> BighelpShortcutHostServices {
        let usesDemo = arguments.contains("-use-demo-fixtures") || arguments.contains("-disable-demo-delays")
        let demo: @MainActor () -> Bool = { usesDemo && !connections.isDirectSelected }
        let demoBoards = DemoAgentBoardClient()
        return BighelpShortcutHostServices(
            hostName: { demo() ? "Demo computer" : connections.selectedDirectHost?.name },
            hermesVersion: {
                if demo() { return "0.21.4" }
                guard let owner = connections.owner, let workspace = connections.workspace,
                      let stats = try? await workspace.perform(.systemStatus, payload: [:], owner: owner)
                else { return nil }
                return stats["hermes_version"]?.string
            },
            boards: {
                if demo() { return demoBoards }
                guard let owner = connections.owner, let workspace = connections.workspace,
                      connections.capabilities.supports(.agentBoard, owner: owner) else { return nil }
                return DirectHermesAgentBoardClient(
                    workspace: workspace, owner: owner,
                    supportsFeedback: connections.capabilities.supports(.agentBoardFeedback, owner: owner))
            },
            kanban: {
                if demo() { return DemoKanbanService.shared }
                guard let owner = connections.owner, connections.hosts.selectedWorkspace?.nativeClient != nil else {
                    return nil
                }
                return LiveKanbanService(
                    host: owner.authority,
                    currentOwner: { connections.owner },
                    makeClient: { owner in
                        connections.hosts.selectedWorkspace?.nativeClient?
                            .makeKanbanClient(owner: owner, currentOwner: { connections.owner })
                    })
            },
            workflows: {
                if demo() { return DemoWorkflowsClient.shared }
                guard connections.owner != nil else { return nil }
                return DirectHermesWorkflowsClient(currentWorkspace: { [weak connections] in connections?.workspace })
            },
            hostID: { demo() ? nil : connections.selectedDirectHost?.id }
        )
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    /// The Watch talks through the same live host as Shortcuts, so it works
    /// with bighelp closed; demo runs use the local fixtures.
    private static func makeWatchRelay(_ composition: BighelpAppComposition, connections: WorkspaceConnectionStore,
                                       arguments: [String]) -> WatchRelay {
        #if DEBUG
        if arguments.contains("-use-demo-fixtures") {
            let demo = BighelpShortcutWorkspace(
                appState: composition.appState, agents: composition.agentDirectory,
                runtimeDefaults: composition.agentRuntimeDefaults, catalog: composition.sessionCatalog,
                featureStore: composition.featureStore, newChatCoordinator: composition.newChatCoordinator)
            let boards = DemoAgentBoardClient()
            return WatchRelay(workspace: { demo }, boards: { boards }, hasHost: { true }, hostKey: { "demo" })
        }
        #endif
        let shortcuts = composition.shortcutService
        return WatchRelay(
            workspace: { try await shortcuts.connectedWorkspace() },
            boards: {
                guard let owner = connections.owner, let workspace = connections.workspace,
                      connections.capabilities.supports(.agentBoard, owner: owner) else { return nil }
                return DirectHermesAgentBoardClient(
                    workspace: workspace, owner: owner,
                    supportsFeedback: connections.capabilities.supports(.agentBoardFeedback, owner: owner))
            },
            hasHost: { connections.hosts.selectedHostID != nil },
            hostKey: { WatchRelay.hostKey(for: connections.hosts.selectedHostID) },
            requiresBinding: { connections.hosts.hosts.contains(where: \.isOpenClaw) }
        )
    }
    #endif

    /// A reply typed on an alert and the island's Approve and Deny reach the computer through the
    /// same live host as Shortcuts, so they work with Bighelp closed.
    private static func configureOutsideActions(_ shortcuts: BighelpShortcutService, hostRegistry: BighelpHostRegistry,
                                                notifications: BighelpManagedNotificationComposition) {
        var actions = ChatOutsideActions(
            connect: { try await shortcuts.connectedWorkspace() },
            selectedHostID: { [weak hostRegistry] in hostRegistry?.selectedHostID },
            selectHost: { id in (try? shortcuts.useGateway(id)) != nil })
        // An action can be what started the app: the saved notification setup may load a moment later.
        @MainActor func service() async -> BighelpManagedNotificationService? {
            for _ in 0..<20 {
                if let service = notifications.service { return service }
                try? await Task.sleep(for: .milliseconds(250))
            }
            return notifications.service
        }
        actions.alertTarget = { open in await service()?.outsideTarget(for: open) }
        actions.rowTarget = { rowID in await service()?.outsideTarget(opaqueSessionID: rowID) }
        ChatOutsideActions.shared = actions
        #if os(iOS) && !targetEnvironment(macCatalyst)
        BighelpActivityActions.decide = { rowID, approves, command in
            await ChatOutsideActions.shared?.receiveDecision(rowID: rowID, approves: approves, command: command)
        }
        #endif
    }

    /// A share the share sheet's Send saved goes to the default bot through the same live host as
    /// Shortcuts (#1069), so it goes with Bighelp in the background too. Demo runs use the local fixtures.
    private static func configurePendingShares(_ composition: BighelpAppComposition,
                                               connections: WorkspaceConnectionStore, usesDemoWorkspace: Bool) {
        let shortcuts = composition.shortcutService
        let live = PendingShareSender.live({ try await shortcuts.connectedWorkspace(needs: .chats) },
                                           scope: { connections.owner?.cacheScopeID },
                                           isOpenClaw: { connections.workspace?.usesOpenClaw == true },
                                           botChat: { agentID in
            guard let owner = connections.owner else { throw WorkspaceClientError.ownerChanged }
            return try await connections.openCanonicalSession(agentID, owner)
        })
        let demoHosts = composition.demoHosts
        let demoWorkspace = BighelpShortcutWorkspace(
            appState: composition.appState, agents: composition.agentDirectory,
            runtimeDefaults: composition.agentRuntimeDefaults, catalog: composition.sessionCatalog,
            featureStore: composition.featureStore, newChatCoordinator: composition.newChatCoordinator)
        let demo = PendingShareSender.live({ demoWorkspace }, scope: {
            (try? WorkspaceAuthority.fixture(id: demoHosts.selectedHostID ?? "demo"))?.cacheScopeID
        }, botChat: { agentID in
            try DemoSessionCatalogClient.canonicalID(profileID: agentID, records: composition.sessionCatalog.records)
        })
        PendingShareSender.shared.bind { earlier, into in
            if usesDemoWorkspace, !connections.isDirectSelected { return try await demo(earlier, into) }
            return try await live(earlier, into)
        }
        PendingShareWakeReceiver.shared.listen()
    }

    #if os(iOS)
    /// CarPlay's voice chat talks through the same live host as Shortcuts;
    /// demo runs use the local fixtures.
    private static func configureCarPlay(_ composition: BighelpAppComposition, hostRegistry: BighelpHostRegistry,
                                         arguments: [String]) {
        BighelpCarPlayServices.settings = composition.settings
        BighelpCarPlayServices.companion = composition.companion
        BighelpCarPlayServices.companionScope = { CompanionSurfaceScope.computer(hostRegistry.activeHostConnectionID) }
        #if DEBUG
        if arguments.contains("-use-demo-fixtures") {
            BighelpCarPlayServices.companionScope = { "fixture-account:fixture-host" }
            let demo = BighelpShortcutWorkspace(
                appState: composition.appState, agents: composition.agentDirectory,
                runtimeDefaults: composition.agentRuntimeDefaults, catalog: composition.sessionCatalog,
                featureStore: composition.featureStore, newChatCoordinator: composition.newChatCoordinator)
            BighelpCarPlayServices.workspace = { demo }
            return
        }
        #endif
        let shortcuts = composition.shortcutService
        // The car starts a chat and talks: it needs the agents, never the chat list.
        BighelpCarPlayServices.workspace = { try await shortcuts.connectedWorkspace(needs: .chats) }
        BighelpCarPlayServices.useGateway = { try shortcuts.useGateway($0) }
        BighelpCarPlayServices.gateways = { shortcuts.availableGateways() }
        BighelpCarPlayServices.agents = { try await shortcuts.availableAgents(on: $0) }
        DeviceToolServices.workspace = { try await shortcuts.connectedWorkspace() }
    }
    #endif

    #if os(visionOS)
    /// The agent in the room talks through the same live host as Shortcuts;
    /// demo runs use the local fixtures.
    private static func makeSpatialAvatar(_ composition: BighelpAppComposition,
                                          arguments: [String]) -> SpatialAvatarModel {
        let shortcuts = composition.shortcutService
        #if DEBUG
        if arguments.contains("-use-demo-fixtures") {
            let demo = BighelpShortcutWorkspace(
                appState: composition.appState, agents: composition.agentDirectory,
                runtimeDefaults: composition.agentRuntimeDefaults, catalog: composition.sessionCatalog,
                featureStore: composition.featureStore, newChatCoordinator: composition.newChatCoordinator)
            return SpatialAvatarModel { demo }
        }
        #endif
        return SpatialAvatarModel { try await shortcuts.connectedWorkspace() }
    }
    #endif

    private var subagentCanvasFixtureEnabled: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-use-demo-fixtures")
            && ProcessInfo.processInfo.arguments.contains(SubagentCanvasFixtureView.launchArgument)
        #else
        false
        #endif
    }

    private var backgroundResultsFixtureEnabled: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-use-demo-fixtures")
            && ProcessInfo.processInfo.arguments.contains(BackgroundResultsFixtureView.launchArgument)
        #else
        false
        #endif
    }

    private var turnFailureFixtureEnabled: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-use-demo-fixtures")
            && ProcessInfo.processInfo.arguments.contains(ChatTurnFailureFixtureView.launchArgument)
        #else
        false
        #endif
    }

    private var nativeClarificationFixtureEnabled: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-use-demo-fixtures")
            && ProcessInfo.processInfo.arguments.contains("-test-native-clarification-ui")
        #else
        false
        #endif
    }

    /// The page on top is a chat, which fills the half under the fold with its message box and
    /// laptop desk instead of ending at the fold like every other screen.
    private func topPageUsesFoldDeck(_ navigation: AppState) -> Bool {
        if case .chat = navigation.path.last { return true }
        return false
    }

    /// The main screen for the current host (or the local fixtures).
    private func rootShell(native: NativeWorkspaceRuntime?, navigation: AppState) -> RootShellView {
        RootShellView(
            appState: navigation,
            settings: settings,
            featureStore: native?.features ?? featureStore,
            sessionCatalog: native?.sessions ?? sessionCatalog,
            agents: native?.agents ?? agentDirectory,
            agentRuntimeDefaults: native?.defaults ?? agentRuntimeDefaults,
            botModeRooms: native?.rooms ?? botModeRooms,
            demoHosts: demoHosts,
            permissionCenter: permissionCenter,
            personalities: native?.personalities ?? personalities,
            skillsAndTools: native?.skillsAndTools ?? skillsAndTools,
            hermesWorkspaces: native?.projects ?? hermesWorkspaces,
            projectGitClient: native?.projectGitClient ?? projectGitClient,
            userIdentity: userIdentity,
            newChatCoordinator: native?.newChat ?? newChatCoordinator,
            shortcutService: shortcutService,
            usesDemoFixtures: usesDemoFixtures,
            clearLocalCache: clearLocalCache,
            nativeRuntime: native,
            nativeWorkspaceError: nativeWorkspaces.errorMessage,
            reopenNativeWorkspace: { await nativeWorkspaces.reopenIfClosed() },
            agentIsland: agentIsland,
            fleet: fleet
        )
    }

    private func handleScenePhase(_ phase: ScenePhase, native: NativeWorkspaceRuntime?) {
        if phase == .active {
            _ = notificationComposition.retryAfterForeground()
        }
        #if DEBUG && targetEnvironment(simulator)
        // "-test-badge-on-background 3": stand in for a push that badges the icon.
        let arguments = ProcessInfo.processInfo.arguments
        if phase == .background, !BighelpTestBadge.applied,
           let index = arguments.firstIndex(of: "-test-badge-on-background"),
           arguments.indices.contains(index + 1), let count = Int(arguments[index + 1]) {
            BighelpTestBadge.applied = true
            let task = UIApplication.shared.beginBackgroundTask(withName: "test badge")
            Task { @MainActor in
                try? await UNUserNotificationCenter.current().setBadgeCount(count)
                UIApplication.shared.endBackgroundTask(task)
            }
        }
        #endif
        if !usesDemoFixtures, phase == .background {
            native?.publishWidgetsNow()
            #if os(iOS) && !targetEnvironment(macCatalyst)
            BighelpWidgetBackgroundRefresh.scheduleIfWidgets()
            #endif
            (native?.features ?? featureStore).flushChatPersistence()
            // Keep the workspace through a quick trip away; mark the
            // presentation boundary only if the app stays away.
            BighelpBackgroundGrace.shared.begin("workspace") { [nativeWorkspaces, hostRegistry] in
                // Work started outside the app (a Shortcut, CarPlay, an arrival, a run out in
                // Shortcuts) still needs the socket, as RootShellView's closer knows.
                guard BighelpShortcutService.holdsHostConnection == 0 else { return }
                nativeWorkspaces.suspend()
                // Other gateways kept connected for Show every computer close too.
                hostRegistry.keepsOtherHostsConnected = false
            }
        }
        if phase == .active { BighelpBackgroundGrace.shared.cancel() }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if phase == .active { Task { await BighelpActivityKitDriver.dismissFinishedActivities() } }
        #endif
        Task { @MainActor in
            // A newer scene transition may have arrived before this task starts.
            guard scenePhase == phase else { return }
            if phase == .active {
                if !usesFixtureWorkspace {
                    await nativeWorkspaces.refreshCurrentRuntimeForForeground()
                    guard scenePhase == .active, !usesFixtureWorkspace else { return }
                    await permissionCenter.refresh()
                    await reflectiveVisionCamera.update(enabled: settings.reflectiveVisionEnabled)
                    return
                }
                await featureStore.dashboardModel.refreshAfterExternalChange()
                await permissionCenter.refresh()
                await reflectiveVisionCamera.update(
                    enabled: settings.reflectiveVisionEnabled
                )
            } else {
                (native?.features ?? featureStore).flushChatPersistence()
                reflectiveVisionCamera.suspend()
            }
        }
    }

    var body: some Scene {
        WindowGroup(id: SpatialAvatarSceneID.main) {
            if isInjectedUnitTestHost {
                Color.clear
            } else if isModelsPageFixture {
                #if DEBUG && targetEnvironment(simulator)
                ModelAdministrationFixture.rootView()
                #endif
            } else if isPluginUpdateFixture {
                #if DEBUG && targetEnvironment(simulator)
                HostPluginUpdateFixture.rootView()
                #endif
            } else if isSystemPageFixture {
                #if DEBUG && targetEnvironment(simulator)
                SystemPageFixture.rootView()
                #endif
            } else if isSecureInputFixture {
                #if DEBUG && targetEnvironment(simulator)
                DirectHermesSecurePromptFixture.rootView()
                #endif
            } else if isConnectorCardFixture {
                #if DEBUG && targetEnvironment(simulator)
                ConnectorCardFixture.rootView()
                #endif
            } else if let oneHomeFixture {
                oneHomeFixture
            } else if BighelpLoaderGallery.isRequested {
                BighelpLoaderGallery.rootView()
            } else if isCarPlaySessionFixture {
                #if DEBUG && os(iOS) && targetEnvironment(simulator)
                CarPlaySessionFixture.rootView()
                #endif
            } else if ProcessInfo.processInfo.arguments.contains("-test-chat-citations") {
                #if DEBUG && targetEnvironment(simulator)
                ChatCitationFixture()
                #endif
            } else if isMarkdownAttachmentFixture {
                #if DEBUG && targetEnvironment(simulator)
                MarkdownAttachmentFixture.rootView()
                #endif
            } else {
            @Bindable var navigation = nativeWorkspaces.current?.appState ?? appState
            let native = nativeWorkspaces.current
            let notificationContext = notificationComposition.integration.map { integration in
                let generation = hostRegistry.generation
                return BighelpNotificationContext.make(
                    service: integration.service,
                    isCurrent: {
                        !Task.isCancelled
                            && notificationComposition.owns(
                                integration,
                                registryGeneration: generation
                            )
                    }
                )
            }
            Group {
                if nativeClarificationFixtureEnabled {
                    #if DEBUG
                    NativeClarificationAcceptanceFixtureView()
                    #endif
                } else if subagentCanvasFixtureEnabled {
                    #if DEBUG
                    SubagentCanvasFixtureView()
                    #endif
                } else if turnFailureFixtureEnabled {
                    #if DEBUG
                    ChatTurnFailureFixtureView()
                    #endif
                } else if backgroundResultsFixtureEnabled {
                    #if DEBUG
                    NavigationStack { BackgroundResultsFixtureView() }
                    #endif
                } else if let cardCatalogFixtureURL {
                    BighelpCardCatalogView.fixture(
                        indexURL: cardCatalogFixtureURL,
                        cacheURL: FileManager.default.temporaryDirectory.appending(
                            path: "loopdy-card-catalog-fixture-cache.json"
                        ),
                        installedVersions: cardCatalogInstalledVersions
                    )
                } else {
                    NavigationStack(path: $navigation.path) {
                        rootShell(native: native, navigation: navigation)
                    }
                    // Half-folded, whatever is on top ends at the fold; only a chat uses the half under it.
                    .modifier(BighelpFoldBoundary(pageUsesDeck: topPageUsesFoldDeck(navigation)))
                    .modifier(BighelpSideMenuHost(menu: sideMenu))
                    // The iPhone Duo open: the list beside the page.
                    .modifier(BighelpSplitColumnHost(column: splitColumn))
                    // Which iPhone Duo screen this is, for every screen, pushed ones too.
                    .modifier(BighelpScreenPostureReader())
                    // Around the Dynamic Island: which agent is working, on what.
                    .environment(\.agentActivityInIsland, agentIsland.isAvailable)
                    #if !targetEnvironment(macCatalyst)
                    .overlay(alignment: .top) { AgentActivityIslandLayer(model: agentIsland) }
                    // Reconnecting after time away, shown without closing what's open.
                    .overlay { ConnectionIslandLayer().allowsHitTesting(false) }
                    #endif
                    // An agent showing the person around: the island bar and the chat's dock (#662).
                    .overlay { DriveOverlayLayer() }
                    .modifier(VoiceLaunchCoverOverlay())
                    .statusBarHidden(agentIsland.hidesStatusBar)
                    .animation(.snappy, value: agentIsland.hidesStatusBar)
                }
            }
            .environment(\.bighelpHostRegistry, hostRegistry)
            .environment(\.workspaceConnections, workspaceConnections)
            .environment(\.bighelpNotificationContext, notificationContext)
            .task(id: nativeWorkspaces.synchronizationKey) {
                await nativeWorkspaces.synchronize()
            }
            // The Bots view's order, sections and bot settings from the person's computers.
            .task(id: Self.botsAppStateKey(connections: workspaceConnections, registry: hostRegistry,
                                           isActive: scenePhase == .active)) {
                guard scenePhase == .active else { return }
                await BotsAppStateSync.shared.sync()
            }
            .environment(\.managedNotificationService, notificationComposition.service)
            .task(id: notificationComposition.revision.description + ":" + hostRegistry.generation.uuidString + ":" + String(scenePhase == .active)) {
                guard scenePhase == .active, notificationComposition.integration != nil else { return }
                let generation = hostRegistry.generation
                await notificationComposition.recoverForeground {
                    !Task.isCancelled && scenePhase == .active
                        && hostRegistry.generation == generation
                }
            }
            .modifier(BighelpLiveAlertsWhileOpen(
                isOpen: scenePhase == .active || BighelpPlatform.isMac, isEnabled: !usesDemoFixtures,
                connections: workspaceConnections, composition: notificationComposition))
            .onReceive(NotificationCenter.default.publisher(
                for: UIApplication.protectedDataDidBecomeAvailableNotification
            )) { _ in
                _ = notificationComposition.retryAfterProtectedDataBecomesAvailable()
                Task { await nativeWorkspaces.reopenIfClosed() }
            }
            .environment(\.directHermesWorkspace, hostRegistry.selectedWorkspace)
            .environment(\.bighelpUIV2Enabled, settings.uiV2Enabled)
            .environment(\.bighelpUIV3Enabled, settings.interfaceVersion == .v3)
            .environment(\.nerdModeEnabled, settings.nerdModeEnabled)
            .progressViewStyle(BighelpLifterProgressStyle())
            .modifier(BighelpTextSizing())
            #if os(visionOS)
            .modifier(SpatialAvatarMainWindowHooks(model: spatialAvatar))
            // No app-wide tint here: visionOS would fill every toolbar button with it.
            .modifier(BighelpVisionInk())
            #else
            // The color picked in Appearance for every control that doesn't set its own.
            .bighelpAppTint()
            .modifier(BighelpMacWindowStyle(sideMenu: sideMenu))
            #endif
            .environment(\.companionStore, companion)
            .environment(\.providerLogoStore, providerLogoStore)
            .environment(\.companionAgentScope, companionAgentScope)
            .modifier(AgentLookPublishing(scope: companionAgentScope,
                                          profiles: (nativeWorkspaces.current?.agents ?? agentDirectory).profiles,
                                          fleet: fleet.snapshots))
            .environment(\.bighelpCardDataClient, usesFixtureWorkspace
                ? bighelpCardDataClient : BighelpCardStaticDataClient() as any BighelpCardDataFetching)
            .onChange(of: navigation.activeConversationID) { _, _ in
                (native?.features ?? featureStore).invalidateLiveVoice()
            }
            .environment(
                \.appAppearance,
                settings.appearanceContext
            )
            .environment(\.reflectiveVisionEnabled, settings.reflectiveVisionEnabled)
            .environment(\.reflectiveVisionCamera, reflectiveVisionCamera)
            .environment(\.subagentStreamAcceptanceFixture, subagentStreamAcceptanceFixture)
            .preferredColorScheme(settings.appearance.preferredColorScheme)
            .onChange(of: settings.appearance) { _, appearance in BighelpWindowAppearance.apply(appearance) }
            .task(id: scenePhase) {
                // Opened and backgrounded for usage numbers; also sends what the notification extension counted.
                TelemetryLifecycle.shared.scenePhaseChanged(to: scenePhase)
                guard scenePhase == .active else { return }
                BighelpWindowAppearance.apply(settings.appearance)
                // Opening bighelp is "I've seen it": the icon badge goes away.
                await BighelpAppBadge.clear()
                await providerLogoStore?.refreshIfNeeded()
                await TemplateCatalogStore.shared.refreshIfNeeded()
            }
            .task(id: settings.reflectiveVisionEnabled) {
                await BighelpProactiveNotificationOpenCenter.shared.activate()
                await reflectiveVisionCamera.update(enabled: settings.reflectiveVisionEnabled)
            }
            .onChange(of: permissionCenter.status(for: .camera).authorization) { _, status in
                guard status == .authorized, settings.reflectiveVisionEnabled else { return }
                Task { await reflectiveVisionCamera.update(enabled: true) }
            }
            .onChange(of: scenePhase) { _, phase in handleScenePhase(phase, native: native) }
            }
        }
        .commands { BighelpMenuCommands() }
        #if os(visionOS)
        // bighelp always starts in its own window; simple mode is a choice.
        .defaultLaunchBehavior(.presented)
        #endif
        #if os(visionOS)
        SpatialAvatarScenes(model: spatialAvatar, settings: settings, companion: companion,
                            companionAgentScope: companionAgentScope, permissionCenter: permissionCenter)
        KanbanWindowScene(settings: settings, companion: companion, companionAgentScope: companionAgentScope)
        #endif
    }

    /// One home's new screens alone on made-up data, each behind its own launch argument, before
    /// the shell shows them. One home: the wiring step can drop the ones the shell shows.
    private var oneHomeFixture: AnyView? {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-test-home-chrome") { return AnyView(HomeChromeFixture()) }
        if arguments.contains(ChatsInboxFixture.launchArgument) { return AnyView(ChatsInboxFixture.view()) }
        if arguments.contains(NewChatFixture.launchArgument) { return AnyView(NewChatFixture.makeView()) }
        if arguments.contains(TodayFixture.launchArgument) { return AnyView(TodayFixture()) }
        if arguments.contains(WorkFixture.launchArgument) { return AnyView(NavigationStack { WorkFixture.view() }) }
        if arguments.contains(SpacesTodayFixture.launchArgument) { return AnyView(SpacesTodayFixture()) }
        #endif
        return nil
    }

    private var isModelsPageFixture: Bool {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.arguments.contains(ModelAdministrationFixture.launchArgument)
        #else
        false
        #endif
    }

    private var isPluginUpdateFixture: Bool {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.arguments.contains(HostPluginUpdateFixture.launchArgument)
        #else
        false
        #endif
    }

    private var isSystemPageFixture: Bool {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.arguments.contains(SystemPageFixture.launchArgument)
        #else
        false
        #endif
    }

    private var isSecureInputFixture: Bool {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.arguments.contains(DirectHermesSecurePromptFixture.launchArgument)
        #else
        false
        #endif
    }

    private var isConnectorCardFixture: Bool {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.arguments.contains(ConnectorCardFixture.launchArgument)
        #else
        false
        #endif
    }

    private var isMarkdownAttachmentFixture: Bool {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.arguments.contains(MarkdownAttachmentFixture.launchArgument)
        #else
        false
        #endif
    }

    private var isCarPlaySessionFixture: Bool {
        #if DEBUG && os(iOS) && targetEnvironment(simulator)
        ProcessInfo.processInfo.arguments.contains(CarPlaySessionFixture.launchArgument)
        #else
        false
        #endif
    }

    private var isInjectedUnitTestHost: Bool {
        #if DEBUG
        // Hosted unit tests exercise their own stores. Starting a saved real
        // host's UI and network lifecycle here makes those tests operate on
        // unrelated user data and contaminates main-actor latency measurements.
        // UI tests launch a separate, uninjected application process.
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        #else
        false
        #endif
    }

    private var usesFixtureWorkspace: Bool {
        // Only synthetic previews use the fixture feature graph. Production
        // chat is selected from the independently authenticated host registry.
        usesDemoFixtures && hostRegistry.selectedHostID == nil
    }

    private var companionAgentScope: String {
        #if DEBUG
        if usesDemoFixtures { return "fixture-account:fixture-host" }
        #endif
        return CompanionSurfaceScope.computer(hostRegistry.activeHostConnectionID)
    }

}

private extension AppAppearance {
    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
/// UI tests badge the icon once, on the first trip to the background.
@MainActor
enum BighelpTestBadge {
    static var applied = false
}
#endif
