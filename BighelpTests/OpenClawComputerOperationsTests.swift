import Foundation
import Testing
@testable import Bighelp

/// The app's own Hermes clients, pointed at the adapter the way `DirectHermesClient` points them:
/// socket calls go to `rpc`, HTTP routes to `http`. A read of a Hermes route past the adapter never
/// leaves the app on an OpenClaw computer (`DirectHermesAuthenticator.authenticatedResponse`).
@MainActor
final class OpenClawAdaptedHost: DirectHermesRPC, DirectHermesAuthenticatedHTTP, DirectHermesNativeHTTP {
    var onEvent: ((DirectHermesEvent) -> Void)?
    let scripted: OpenClawScriptedGateway
    let owner: WorkspaceOwner

    init(_ scripted: OpenClawScriptedGateway) throws {
        self.scripted = scripted
        owner = WorkspaceOwner(authority: try .direct(endpointIdentity: "https://gateway.example",
                                                      providerID: "openclaw", userID: "device"),
                               authenticationGeneration: UUID(), connectionGeneration: UUID())
    }

    func request(_ method: String, params: [String: BighelpJSONValue]) async throws -> BighelpJSONValue {
        try await scripted.gateway.rpc(method, params)
    }

    func disconnect() async {}

    func request(_ request: DirectHermesHTTPRequest) async throws -> BighelpJSONValue {
        try await scripted.gateway.http(request)
    }

    func nativeResponse(_ request: DirectHermesHTTPRequest,
                        requestGuard: DirectHermesNativeRequestGuard?) async throws -> DirectHermesHTTP.Response {
        guard request.path.hasPrefix("/api/plugins/loopdy/") else { throw DirectHermesError.rpcRejected(code: -32601) }
        let url = try #require(URL(string: "https://gateway.example" + request.path))
        let answer = try #require(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil,
                                                  headerFields: ["Content-Type": "text/plain; charset=utf-8"]))
        return .init(http: answer, body: Data("Not Found".utf8))
    }
}

/// What a person does to a computer and its bots outside a chat, as an OpenClaw 2026.12.22 Gateway
/// answered it. Rows, replies and refusals were recorded from a real Gateway; folders are made-up paths.
@MainActor
struct OpenClawComputerOperationsTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    static let admin = ["operator.read", "operator.write", "operator.approvals", "operator.questions", "operator.admin"]

    // MARK: Deleting a bot

    /// `agents.list` rows: the default bot, and two a person made.
    static let roster = #"""
    [{"id":"main","name":"Main","workspace":"/home/sample/workspace","workspaceGit":false,"agentRuntime":{"id":"auto","cloudPlacementSupported":false,"devicePlacementSupported":false,"source":"implicit"},"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","model":{"primary":"fake/fake-model"},"defaultPermissionMode":"full"},
     {"id":"spare","name":"spare","identity":{"name":"spare"},"workspace":"/home/sample/workspace/spare","workspaceGit":true,"agentRuntime":{"id":"auto","cloudPlacementSupported":false,"devicePlacementSupported":false,"source":"implicit"},"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","model":{"primary":"fake/fake-model"},"defaultPermissionMode":"full","createdVia":"operator","creatorAgentId":null,"createdAt":1798514416389},
     {"id":"tidy","name":"tidy","identity":{"name":"tidy"},"workspace":"/home/sample/thesis","workspaceGit":true,"agentRuntime":{"id":"auto","cloudPlacementSupported":false,"devicePlacementSupported":false,"source":"implicit"},"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","model":{"primary":"fake/fake-model"},"defaultPermissionMode":"full","createdVia":"operator","creatorAgentId":null,"createdAt":1798514414660}]
    """#
    static let skillNames = #"{"skills":[{"name":"canvas"},{"name":"github"},{"name":"healthcheck"}]}"#
    static let deleted = #"""
    {"ok":true,"agentId":"tidy","removedBindings":0,"removed":[{"path":"/home/sample/state/agents/tidy/agent/openclaw-agent.sqlite","method":"trash"},{"path":"/home/sample/state/agents/tidy/agent","method":"trash"},{"path":"/home/sample/state/agents/tidy/sessions","method":"trash"}],"failed":[]}
    """#
    /// The Gateway's answer to a pairing without Manage this Gateway.
    static let needsAdmin = #"{"code":"FORBIDDEN","message":"missing scope: operator.admin","details":{"code":"MISSING_SCOPE","missingScope":"operator.admin","requiredScopes":["operator.admin"]}}"#
    static let legacyOwner = #"{"code":"INVALID_REQUEST","message":"Agent \"spare\" owns the legacy shared auth store and cannot be deleted. Run openclaw doctor --fix to migrate shared auth, then retry."}"#

    /// The folders on the Gateway's computer: each with its files and when they were written, in milliseconds.
    @MainActor private final class Folders {
        /// The real roster's folders, as `workspace` in `agents.list`. `tidy` got one of the person's own.
        var files: [String: [String: Int]] = [
            "/home/sample/workspace/spare": ["SOUL.md": 1_798_514_416_000],
            "/home/sample/thesis": ["SOUL.md": 1_798_514_414_000, "MEMORY.md": 1_798_514_500_000, "chapter1.md": 1_798_514_600_000]]
        var trash: [String] = []

        /// OpenClaw writes its templates into a bot's folder where they are missing, and leaves what is there.
        func seed(_ folder: String, at time: Int) {
            for name in ["AGENTS.md", "SOUL.md", "USER.md", "BOOTSTRAP.md"] where files[folder]?[name] == nil {
                files[folder, default: [:]][name] = time
            }
        }
    }

    /// A Gateway with three bots that makes, moves and removes them the way the real one did.
    private func bots(scopes: [String] = admin, folders: Folders? = nil, plugin: [String: Object]? = nil,
                      revision: (() -> String)? = nil, configExtra: Object = [:],
                      jobs: [JSON] = [], active: [JSON] = [], failMutation: Bool = false, delayedReload: Bool = false)
        throws -> (OpenClawScriptedGateway, DirectHermesProfileLifecycleClient) {
        let scripted = try OpenClawScriptedGateway(methods: ["agents.create", "agents.update", "agents.delete", "agents.files.list",
            "skills.status", "chat.send", "config.get", "config.patch", "cron.list"] + (plugin == nil ? [] : ["bighelp.preferences"]), scopes: scopes)
        let folders = folders ?? Folders()
        scripted.agents = try #require(try OpenClawScriptedGateway.json(Self.roster).array)
        var saved = plugin ?? [:]
        var revisions = saved.mapValues { _ in 1 }
        var reloadReads = 0
        var removalWritten = false
        func index(_ id: JSON?) throws -> Int {
            try #require(scripted.agents.firstIndex { $0.object?["id"] == id })
        }
        func folder(_ id: JSON?) throws -> String { try #require(scripted.agents[index(id)].object?["workspace"]?.string) }
        scripted.answer = { [unowned scripted] method, params in
            switch method {
            case "skills.status": return try OpenClawScriptedGateway.json(Self.skillNames)
            case "agents.create":
                #expect(Set(params.keys) == ["name", "agentId", "onboarding"])
                let made = 1_798_600_000_000
                let path = "/home/sample/workspace/" + (try #require(params["agentId"]?.string))
                folders.seed(path, at: made - 800)
                scripted.agents.append(.object(["id": params["agentId"] ?? .null, "name": params["name"] ?? .null,
                                                "workspace": .string(path), "createdAt": .integer(made)]))
                return .object(["ok": .boolean(true), "agentId": params["agentId"] ?? .null, "workspace": .string(path)])
            case "agents.update":
                let at = try index(params["agentId"])
                let path = try #require(params["workspace"]?.string)
                folders.seed(path, at: 1_798_600_001_000)
                scripted.agents[at] = .object((scripted.agents[at].object ?? [:]).merging(["workspace": .string(path)]) { $1 })
                return .object(["ok": .boolean(true), "agentId": params["agentId"] ?? .null])
            case "agents.files.list":
                let path = try folder(params["agentId"])
                let files = ["AGENTS.md", "SOUL.md", "USER.md", "MEMORY.md"].map { name -> JSON in
                    guard let time = folders.files[path]?[name] else { return .object(["name": .string(name), "missing": .boolean(true)]) }
                    return .object(["name": .string(name), "missing": .boolean(false), "updatedAtMs": .integer(time)])
                }
                return .object(["agentId": params["agentId"] ?? .null, "workspace": .string(path), "files": .array(files)])
            case "agents.delete":
                Issue.record("The safe removal path must not call a filesystem-moving API")
                throw DirectHermesError.invalidResponse
            case "config.get":
                let entries = Dictionary(uniqueKeysWithValues: scripted.agents.compactMap { row -> (String, JSON)? in
                    guard let id = row.object?["id"]?.string else { return nil }
                    return (id, .object(["workspace": row.object?["workspace"] ?? .null]))
                })
                let source = configExtra.merging(["agents": .object(["entries": .object(entries)])]) { _, new in new }
                if removalWritten { reloadReads += 1 }
                let applied = delayedReload && removalWritten && reloadReads == 1 ? "pending" : "applied"
                return .object(["valid": .boolean(true), "hash": .string(revision?() ?? "review"),
                    "configRevisionHash": .string("applied"), "appliedConfigHash": .string(applied),
                    "sourceConfig": .object(source)])
            case "cron.list":
                #expect(params["agentId"] == .string("tidy"))
                #expect(params["includeDisabled"] == .boolean(true))
                return .object(["jobs": .array(jobs), "hasMore": .boolean(false)])
            case "sessions.list":
                #expect(params["agentId"] == .string("tidy") && params["activeOnly"] == .boolean(true))
                return .object(["sessions": .array(active), "hasMore": .boolean(false)])
            case "config.patch":
                #expect(scopes.contains("operator.admin"))
                #expect(params["baseHash"] == .string(revision?() ?? "review"))
                #expect(try OpenClawScriptedGateway.json(try #require(params["raw"]?.string)) ==
                    .object(["agents": .object(["entries": .object(["tidy": .null])])]))
                if failMutation { throw DirectHermesError.disconnected(outcomeUnknown: true) }
                removalWritten = true
                scripted.agents.removeAll { $0.object?["id"] == .string("tidy") }
                return .object(["ok": .boolean(true), "changedPaths": .array([.string("agents.entries.tidy")])])
            case "bighelp.preferences":
                guard params["agent"]?.string != nil, let item = params["item"]?.string,
                      (try? index(params["agent"])) != nil else { throw DirectHermesError.invalidResponse }
                if let value = params["value"]?.object {
                    #expect(params["revision"]?.integer == revisions[item] ?? 0)
                    saved[item] = value
                    revisions[item, default: 0] += 1
                    return .object(["revision": .integer(revisions[item] ?? 0)])
                }
                return .object(["revision": .integer(revisions[item] ?? 0), "value": saved[item].map(JSON.object) ?? .null])
            default: throw DirectHermesError.invalidResponse
            }
        }
        let host = try OpenClawAdaptedHost(scripted)
        let owner = host.owner
        return (scripted, DirectHermesProfileLifecycleClient(rpc: host, http: host, owner: owner, currentOwner: { owner }))
    }

    /// A custom workspace or a guessed disposable suffix is never moved or
    /// deleted: only the exact reviewed config entry is removed.
    @Test(arguments: ["sibling", "suffix", "ordinary", "nested", "reload"])
    func safeRemovalPreservesEveryWorkspace(_ scenario: String) async throws {
        let folders = Folders()
        let sibling = "/home/sample/thesis-bighelp-deleted-tidy"
        if scenario == "sibling" || scenario == "suffix" {
            folders.files[sibling] = ["unrelated.md": 1_798_514_600_000]
        }
        let (scripted, client) = try bots(folders: folders, delayedReload: scenario == "reload")
        var row = try #require(scripted.agents[2].object)
        if scenario == "suffix" { row["workspace"] = .string(sibling) }
        if scenario == "nested" {
            let parent = try #require(scripted.agents[0].object?["workspace"]?.string)
            row["workspace"] = .string(parent + "/tidy")
            folders.files[parent + "/tidy"] = ["keep.md": 1_798_514_600_000]
        }
        scripted.agents[2] = .object(row)
        let original = folders.files
        let roster = scripted.agents
        let review = try await client.prepareDelete(profileID: "tidy")
        var retired: HermesProfileLifecycleChange?
        let result = try await client.delete(reviewed: review) { retired = $0 }
        #expect(retired == .deleted(profileID: "tidy"))
        #expect(result.catalog.profiles.map(\.id) == ["default", "spare"])
        #expect(!scripted.methods.contains("agents.update"))
        #expect(!scripted.methods.contains("agents.delete"))
        #expect(scripted.methods.filter { $0 == "config.patch" }.count == 1)
        #expect(scripted.agents == Array(roster.dropLast()))
        #expect(folders.files == original)
        #expect(folders.trash.isEmpty)
    }

    @Test(arguments: ["missing", "shared", "job", "session", "binding", "stale", "failed"])
    func unsafeRemovalDoesNotChangeConfigurationOrWorkspace(_ scenario: String) async throws {
        let folders = Folders()
        var rev = "first"
        let (scripted, client) = try bots(folders: folders, revision: { rev },
            configExtra: scenario == "binding" ? ["bindings": .array([.object(["agentId": .string("tidy")])])] : [:],
            jobs: scenario == "job" ? [.object(["agentId": .string("tidy"), "enabled": .boolean(false)])] : [],
            active: scenario == "session" ? [.object(["agentId": .string("tidy"), "hasActiveRun": .boolean(true)])] : [],
            failMutation: scenario == "failed")
        var row = try #require(scripted.agents[2].object)
        if scenario == "missing" { row["workspace"] = nil }
        if scenario == "shared" { row["workspace"] = scripted.agents[1].object?["workspace"] }
        scripted.agents[2] = .object(row)
        let original = folders.files
        let roster = scripted.agents
        if scenario == "stale" || scenario == "failed" {
            let review = try await client.prepareDelete(profileID: "tidy")
            if scenario == "stale" { rev = "second" }
            await #expect(throws: (any Error).self) {
                _ = try await client.delete(reviewed: review) { _ in
                    if scenario == "stale" { Issue.record("Retired local state for a stale review") }
                }
            }
        } else {
            await #expect(throws: HermesProfileLifecycleError.self) {
                _ = try await client.prepareDelete(profileID: "tidy")
            }
        }
        #expect(scripted.methods.filter { $0 == "config.patch" }.count == (scenario == "failed" ? 1 : 0))
        #expect(!scripted.methods.contains("agents.update"))
        #expect(!scripted.methods.contains("agents.delete"))
        #expect(scripted.agents == roster)
        #expect(folders.files == original)
        #expect(folders.trash.isEmpty)
    }

    /// Old instructions next door do not make the next numbered folder disposable.
    @Test func creatingABotNeverReassignsItToAGuessedSibling() async throws {
        let folders = Folders()
        let sibling = "/home/sample/workspace/sam-2"
        folders.files["/home/sample/workspace/sam"] = ["MEMORY.md": 1_798_000_100_000]
        folders.files[sibling] = ["IDENTITY.md": 1_798_600_000_000, "unrelated.md": 1_798_600_000_000]
        let original = folders.files[sibling]
        let (scripted, _) = try bots(folders: folders)
        _ = try await scripted.gateway.rpc("profiles.create", ["name": .string("sam")])
        #expect(!scripted.methods.contains("agents.update"))
        #expect(folders.files[sibling] == original)
    }

    /// The plugin keeps a bot's choices by its name, also after the bot is gone.
    @Test func aNewBotHasNoneOfTheChoicesSavedForADeletedOne() async throws {
        let old: [String: Object] = ["voice": ["voiceId": .string("deep")], "personalities": ["gruff": .object(["system_prompt": .string("Be gruff.")])],
                                     "projects": ["abc": .object(["archived": .string("1")])], "avatar": ["found": .boolean(true)],
                                     "display": ["description": .string("The old one")]]
        let (scripted, _) = try bots(plugin: old)
        #expect(scripted.gateway.workspace.sharedAvailable)
        _ = try await scripted.gateway.rpc("profiles.create", ["name": .string("sam"), "description": .string("New")])
        for item in ["voice", "personalities", "projects"] {
            #expect(try await scripted.gateway.workspace.sharedRead("sam", item)?.value == [:])
        }
        #expect(try await scripted.gateway.workspace.sharedRead("sam", "avatar")?.value == ["found": .boolean(false)])
        #expect(try await scripted.gateway.workspace.sharedRead("sam", "display")?.value == ["description": .string("New")])
    }

    @Test func aRefusedDeleteKeepsTheBotsDeviceSettings() async throws {
        let (scripted, client) = try bots(jobs: [.object(["agentId": .string("tidy")])])
        let workspace = try #require(scripted.gateway.workspace as OpenClawWorkspace?)
        let before = try await workspace.speechChoices(agent: "tidy")
        try await workspace.setSpeech(.init(voice: "deep", model: "", speed: nil), before: before) { true }
        await #expect(throws: HermesProfileLifecycleError.self) { _ = try await client.prepareDelete(profileID: "tidy") }
        #expect(try await workspace.speechChoices(agent: "tidy").value.voice == "deep")
    }

    @Test(arguments: [true, false])
    func directDeleteRequestsRequireAdminAndAReviewedRevision(_ admin: Bool) async throws {
        let (scripted, client) = try bots(scopes: admin ? Self.admin : Array(Self.admin.dropLast()))
        #expect(scripted.gateway.workspace.canRemoveAgents == admin)
        await #expect(throws: HermesProfileLifecycleError.currentProfileProtected) {
            _ = try await client.prepareDelete(profileID: "default")
        }
        if !admin {
            await #expect(throws: HermesProfileLifecycleError.self) { _ = try await client.prepareDelete(profileID: "tidy") }
        }
        await #expect(throws: DirectHermesError.self) {
            _ = try await scripted.gateway.http(.init(path: "/api/profiles/tidy", method: .delete))
        }
        await #expect(throws: DirectHermesError.self) {
            _ = try await scripted.gateway.http(.init(path: "/api/profiles/tidy", method: .delete, body: ["revision": .string("stale")]))
        }
        #expect(!scripted.methods.contains("config.patch"))
        #expect(!scripted.methods.contains("agents.delete"))
        #expect(!scripted.methods.contains("agents.update"))
        #expect(scripted.agents.count == 3)
    }

    // MARK: Clean up chats

    /// `sessions.list` rows of one bot: two blank chats, an archived chat, a used chat and its Bot Chat.
    static let clerkChats = #"""
    [{"key":"agent:clerk:bighelp:0a304962-ac07-4a8d-80df-04c0ce27b1c2","sessionModelRevision":"QX4tWZ0mOmo3SfWXcc7yB4grkX8AiV1AvwIR_hcfFoA","visibility":"shared","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"}},"createdAt":1798515234777,"kind":"direct","classification":"direct","agentId":"clerk","isMain":false,"isDock":false,"isBackground":false,"displayName":"blank two","hasMessages":false,"chatType":"direct","updatedAt":1798515234777,"archived":false,"pinned":false,"sidebarRoot":false,"unread":false,"sessionId":"6a12724a-f6e0-4677-9baa-191981ced653","lifecycleRevision":"7dd61a76-8d17-4ca7-a4a8-41259ee59abc","thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"snapshotAt":1798515234814,"totalTokens":0,"totalTokensFresh":true,"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":[],"hasActiveRun":false,"activeRunIds":[],"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null},{"key":"agent:clerk:bighelp:30c77ecd-f9e9-4228-819a-32ebc71644bd","sessionModelRevision":"1_DcZCDNc3aSK8o2tk3GqBPjfcgw64tm4U6bjpfJlrA","visibility":"shared","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"}},"createdAt":1798515234719,"kind":"direct","classification":"direct","agentId":"clerk","isMain":false,"isDock":false,"isBackground":false,"displayName":"blank one","hasMessages":false,"chatType":"direct","updatedAt":1798515234719,"archived":false,"pinned":false,"sidebarRoot":false,"unread":false,"sessionId":"d4efaa81-6fdc-4431-8fe8-110b730c2df5","lifecycleRevision":"b28648b6-544a-4f05-ac26-e1ac302164e1","thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"snapshotAt":1798515234814,"totalTokens":0,"totalTokensFresh":true,"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":[],"hasActiveRun":false,"activeRunIds":[],"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null},{"key":"agent:clerk:bighelp:191b2a79-5bdd-44b3-a877-acb2b287191a","sessionModelRevision":"EffW1vZodQQRJmaBeyQeQDwNJ7QVMYmostcc6zoiLow","visibility":"shared","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"}},"archivedBy":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"},"createdAt":1798515233642,"kind":"direct","classification":"direct","agentId":"clerk","isMain":false,"isDock":false,"isBackground":false,"displayName":"apple order","hasMessages":true,"chatType":"direct","updatedAt":1798515234213,"archived":true,"archivedAt":1798515234636,"archiveReason":"manual","pinned":false,"sidebarRoot":false,"unread":true,"lastInteractionAt":1798515233727,"lastActivityAt":1798515234116,"sessionId":"1c124880-43ed-43f6-bfc8-1a43be86c846","lifecycleRevision":"8f933851-dc00-4384-bc68-e7d4b3a29b4d","systemSent":true,"abortedLastRun":false,"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"inputTokens":10,"outputTokens":1,"usageReport":{"state":"available"},"lastRunId":"4d0e1ded-f384-43da-b4b5-d1152e35c121","effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"contextBudgetStatus":{"schemaVersion":1,"source":"pre-prompt-estimate","updatedAt":1798515234043,"provider":"fake","model":"fake-model","route":"fits","shouldCompact":false,"estimatedPromptTokens":17258,"contextTokenBudget":120000,"promptBudgetBeforeReserve":100000,"reserveTokens":20000,"effectiveReserveTokens":20000,"remainingPromptBudgetTokens":82742,"overflowTokens":0,"toolResultReducibleChars":0,"messageCount":0,"unwindowedMessageCount":0,"sessionId":"1c124880-43ed-43f6-bfc8-1a43be86c846"},"lastMessagePreview":"APPLES_OK","lastAssistantMessage":{"text":"APPLES_OK","timestamp":1798515234116},"snapshotAt":1798515234814,"status":"done","suppressErrorNotice":false,"startedAt":1798515234055,"endedAt":1798515234181,"runtimeMs":126,"totalTokens":11,"totalTokensFresh":true,"estimatedCostUsd":0,"placement":{"state":"local","generation":0,"createdAtMs":1798515233908,"updatedAtMs":1798515234177,"stateChangedAtMs":1798515233908},"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":[],"hasActiveRun":false,"activeRunIds":[],"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null},{"key":"agent:clerk:bighelp:a88796f8-f62f-4d00-86aa-eec1c4388316","sessionModelRevision":"vPtO0MnrAOZyIVPIeyWRwNcHz5_giPQIyIHhHYNmbQc","visibility":"shared","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"}},"createdAt":1798515232943,"kind":"direct","classification":"direct","agentId":"clerk","isMain":false,"isDock":false,"isBackground":false,"displayName":"pear order","lastMessagePreview":"PEARS_OK","hasMessages":true,"lastAssistantMessage":{"text":"PEARS_OK","timestamp":1798515233499},"chatType":"direct","updatedAt":1798515233607,"archived":false,"pinned":false,"sidebarRoot":false,"unread":true,"lastInteractionAt":1798515233044,"lastActivityAt":1798515233499,"sessionId":"442f2437-68ad-4e04-b325-22a08476a67e","lifecycleRevision":"f0740b4b-1c17-40b1-aebd-c22045baa6f1","systemSent":true,"abortedLastRun":false,"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"inputTokens":10,"outputTokens":1,"usageReport":{"state":"available"},"lastRunId":"dc74848c-947a-47fa-9eaf-2536c682fe68","effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"contextBudgetStatus":{"schemaVersion":1,"source":"pre-prompt-estimate","updatedAt":1798515233422,"provider":"fake","model":"fake-model","route":"fits","shouldCompact":false,"estimatedPromptTokens":17260,"contextTokenBudget":120000,"promptBudgetBeforeReserve":100000,"reserveTokens":20000,"effectiveReserveTokens":20000,"remainingPromptBudgetTokens":82740,"overflowTokens":0,"toolResultReducibleChars":0,"messageCount":0,"unwindowedMessageCount":0,"sessionId":"442f2437-68ad-4e04-b325-22a08476a67e"},"snapshotAt":1798515234814,"status":"done","suppressErrorNotice":false,"startedAt":1798515233440,"endedAt":1798515233571,"runtimeMs":131,"totalTokens":11,"totalTokensFresh":true,"estimatedCostUsd":0,"placement":{"state":"local","generation":0,"createdAtMs":1798515233270,"updatedAtMs":1798515233569,"stateChangedAtMs":1798515233270},"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":[],"hasActiveRun":false,"activeRunIds":[],"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null},{"key":"agent:clerk:bighelp:bot-chat","sessionModelRevision":"sFMnLItn7VUOUBERuxnaS98La_cV7l1aK2o3NCnveOU","visibility":"shared","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"}},"createdAt":1798515231612,"kind":"direct","classification":"direct","agentId":"clerk","isMain":false,"isDock":false,"isBackground":false,"displayName":"Bot Chat","lastMessagePreview":"BOT_OK","hasMessages":true,"lastAssistantMessage":{"text":"BOT_OK","timestamp":1798515232691},"chatType":"direct","updatedAt":1798515232904,"archived":false,"pinned":false,"sidebarRoot":false,"unread":true,"lastInteractionAt":1798515231761,"lastActivityAt":1798515232691,"sessionId":"20a25b54-0769-4ceb-8f32-63ff146efafc","lifecycleRevision":"1c7f44b5-445f-44da-8466-0125c7ec0d0c","systemSent":true,"abortedLastRun":false,"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"inputTokens":10,"outputTokens":1,"usageReport":{"state":"available"},"lastRunId":"bef40bb1-2583-4086-a3b2-a42528ab5386","effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"contextBudgetStatus":{"schemaVersion":1,"source":"pre-prompt-estimate","updatedAt":1798515232607,"provider":"fake","model":"fake-model","route":"fits","shouldCompact":false,"estimatedPromptTokens":17233,"contextTokenBudget":120000,"promptBudgetBeforeReserve":100000,"reserveTokens":20000,"effectiveReserveTokens":20000,"remainingPromptBudgetTokens":82767,"overflowTokens":0,"toolResultReducibleChars":0,"messageCount":0,"unwindowedMessageCount":0,"sessionId":"20a25b54-0769-4ceb-8f32-63ff146efafc"},"snapshotAt":1798515234814,"status":"done","suppressErrorNotice":false,"startedAt":1798515232628,"endedAt":1798515232853,"runtimeMs":225,"totalTokens":11,"totalTokensFresh":true,"estimatedCostUsd":0,"placement":{"state":"local","generation":0,"createdAtMs":1798515232298,"updatedAtMs":1798515232851,"stateChangedAtMs":1798515232298},"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":[],"hasActiveRun":false,"activeRunIds":[],"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null}]
    """#
    static let blankOne = "d4efaa81-6fdc-4431-8fe8-110b730c2df5"
    static let blankTwo = "6a12724a-f6e0-4677-9baa-191981ced653"
    static let appleOrder = "1c124880-43ed-43f6-bfc8-1a43be86c846"
    static let pearOrder = "442f2437-68ad-4e04-b325-22a08476a67e"
    static let botChat = "20a25b54-0769-4ceb-8f32-63ff146efafc"
    /// A chat that is gone, or whose ID is not the one sent.
    static let mainChat = #"{"code":"INVALID_REQUEST","message":"Cannot delete the main session (agent:clerk:main)."}"#
    static let notArchived = #"{"code":"INVALID_REQUEST","message":"Session agent:clerk:bighelp:30c77ecd-f9e9-4228-819a-32ebc71644bd is not archived. Archive it first, then delete it."}"#
    static let stillActive = #"{"code":"UNAVAILABLE","message":"Session agent:clerk:bighelp:30c77ecd-f9e9-4228-819a-32ebc71644bd is still active; try again in a moment."}"#
    static let changed = #"{"code":"INVALID_REQUEST","message":"Session agent:clerk:bighelp:30c77ecd-f9e9-4228-819a-32ebc71644bd changed before deletion. Retry.","details":{"reason":"session-changed"}}"#

    /// The bot's chats as the Gateway kept them. `sessions.describe` answered the list's row without
    /// its last message and with `activitySummary`; a delete took the row away. Times are moved to
    /// end today, the blank chats half a day ago, the pear order 100 days ago and the archived apple order 200 days ago.
    private func chats(scopes: [String] = admin, unsaid: String? = nil, busy: String? = nil,
                       change: [String: Object] = [:]) throws -> (OpenClawScriptedGateway, DirectHermesSessionMaintenanceClient) {
        let scripted = try OpenClawScriptedGateway(methods: ["sessions.describe", "sessions.delete"], scopes: scopes)
        scripted.agents = [.object(["id": .string("main")]), .object(["id": .string("clerk")])]
        let recorded = try #require(try OpenClawScriptedGateway.json(Self.clerkChats).array).compactMap(\.object)
        let shift = Date().timeIntervalSince1970 * 1000 - 1_798_515_234_777
        var rows = recorded.map { row -> Object in
            var row = row
            let ages = [Self.pearOrder: 100.0, Self.appleOrder: 200, Self.blankOne: 0.5, Self.blankTwo: 0.5]
            let age = ages[row["sessionId"]?.string ?? ""] ?? 0
            for field in ["createdAt", "updatedAt", "lastActivityAt", "lastInteractionAt", "startedAt"] {
                if let time = row[field]?.number { row[field] = .number((time + shift - age * 86_400_000).rounded()) }
            }
            // `unsaid`: a row from a Gateway that doesn't say whether the chat has messages.
            if row["sessionId"]?.string == unsaid { row["hasMessages"] = nil }
            return row.merging(change[row["sessionId"]?.string ?? ""] ?? [:]) { _, new in new }
        }
        scripted.answer = { [unowned scripted] method, params in
            switch method {
            case "sessions.list":
                #expect(params["agentId"] == .string("clerk"))
                return .object(["count": .integer(rows.count), "totalCount": .integer(rows.count), "nextOffset": .null,
                                "hasMore": .boolean(false), "sessions": .array(rows.map(JSON.object))])
            case "sessions.describe":
                guard var row = rows.first(where: { $0["key"] == params["key"] }) else { return .object(["session": .null]) }
                row["lastMessagePreview"] = nil
                row["lastAssistantMessage"] = nil
                row["activitySummary"] = .object(["state": .string("unavailable"), "canEnsure": .boolean(true)])
                return .object(["session": .object(row)])
            case "sessions.delete":
                let archivedOnly = params["archivedOnly"] == .boolean(true)
                if !scopes.contains("operator.admin"), !archivedOnly { throw try scripted.refusal(Self.needsAdmin) }
                guard let index = rows.firstIndex(where: { $0["key"] == params["key"] && $0["sessionId"] == params["expectedSessionId"] })
                else { throw try scripted.refusal(Self.changed) }
                if rows[index]["isMain"] == .boolean(true) { throw try scripted.refusal(Self.mainChat) }
                if archivedOnly, rows[index]["archived"] != .boolean(true) { throw try scripted.refusal(Self.notArchived) }
                if rows[index]["sessionId"]?.string == busy { throw try scripted.refusal(Self.stillActive) }
                rows.remove(at: index)
                return .object(["ok": .boolean(true), "key": params["key"] ?? .null, "deleted": .boolean(true),
                                "archived": .array([.string("/home/sample/state/agents/clerk/sessions/chat.jsonl.deleted.zst")])])
            default: throw DirectHermesError.invalidResponse
            }
        }
        let host = try OpenClawAdaptedHost(scripted)
        let owner = host.owner
        return (scripted, DirectHermesSessionMaintenanceClient(
            rpc: host, http: host, owner: owner, currentOwner: { owner },
            resolveClosableRuntime: { _ in throw HermesSessionMaintenanceError.invalidRequest },
            reconcileClosedRuntime: { _ in }))
    }

    private func deletions(_ scripted: OpenClawScriptedGateway) -> [String?] {
        scripted.calls.filter { $0.method == "sessions.delete" }.map { $0.params["expectedSessionId"]?.string }
    }

    @Test func cleanUpChatsLoadsItsCountsAndEveryChat() async throws {
        let (_, client) = try chats()
        let stats = try await client.statistics(profileID: "clerk")
        #expect(stats.total == 5 && stats.activeStore == 4 && stats.archived == 1 && stats.emptyEndedCount == 2)
        #expect(stats.bySource == ["bighelp": 5])
        // The Gateway's list says only whether a chat has messages, so each such chat counts once.
        #expect(stats.messages == 3)
        let listed = try await client.sessions(profileID: "clerk")
        #expect(Set(listed.map(\.id)) == [Self.blankOne, Self.blankTwo, Self.appleOrder, Self.pearOrder, Self.botChat])
        #expect(listed.filter(\.hidden).isEmpty)
        #expect(listed.filter(\.archived).map(\.id) == [Self.appleOrder])
    }

    @Test func emptyChatsAreDeletedByTheIDsThatWereCounted() async throws {
        let (scripted, client) = try chats()
        let review = try await client.prepareEmptyDelete(profileID: "clerk")
        #expect(review.count == 2)
        let result = try await client.deleteEmpty(reviewed: review)
        #expect(result.deleted == 2)
        #expect(Set(deletions(scripted)) == [Self.blankOne, Self.blankTwo])
        #expect(try await client.statistics(profileID: "clerk").total == 3)
    }

    @Test func aBlankChatThatIsOpenIsNotAnEmptyChatToDelete() async throws {
        let (scripted, client) = try chats()
        _ = try await client.statistics(profileID: "clerk")
        try #require(scripted.gateway.sessions[Self.blankTwo]).attached = true
        let review = try await client.prepareEmptyDelete(profileID: "clerk")
        #expect(review.count == 1)
        _ = try await client.deleteEmpty(reviewed: review)
        #expect(deletions(scripted) == [Self.blankOne])
    }

    /// Another device can have New chat open, with a message half typed. Hermes leaves out what has not ended.
    @Test func aBlankChatSomeoneJustMadeIsNotAnEmptyChatToDelete() async throws {
        let made = Date().timeIntervalSince1970 * 1000 - 600_000
        let (scripted, client) = try chats(change: [Self.blankTwo: ["createdAt": .number(made)]])
        let review = try await client.prepareEmptyDelete(profileID: "clerk")
        #expect(review.count == 1)
        _ = try await client.deleteEmpty(reviewed: review)
        #expect(deletions(scripted) == [Self.blankOne])
    }

    @Test func aChatWhoseRowDoesNotSayIsNeverCountedAsEmpty() async throws {
        let (scripted, client) = try chats(unsaid: Self.pearOrder)
        let review = try await client.prepareEmptyDelete(profileID: "clerk")
        #expect(review.count == 2)
        _ = try await client.deleteEmpty(reviewed: review)
        #expect(Set(deletions(scripted)) == [Self.blankOne, Self.blankTwo])
    }

    @Test func selectedChatsAreDeletedAndReadBackAsGone() async throws {
        let (scripted, client) = try chats()
        let review = try await client.prepareBulkDelete(profileID: "clerk", sessionIDs: [Self.pearOrder, Self.appleOrder])
        let result = try await client.deleteBulk(reviewed: review)
        #expect(result.verifiedAbsentIDs == [Self.pearOrder, Self.appleOrder])
        #expect(deletions(scripted) == [Self.pearOrder, Self.appleOrder])
        #expect(try await client.sessions(profileID: "clerk").count == 3)
    }

    @Test func oldChatsArePrunedByAgeAndTheBotChatStays() async throws {
        let (scripted, client) = try chats()
        var filter = HermesSessionPruneFilter()
        let review = try await client.preparePrune(profileID: "clerk", filter: filter)
        #expect(review.sessions.map(\.id) == [Self.pearOrder] && review.skippedOpen == 0)
        filter.includeArchived = true
        filter.olderThanDays = 150
        #expect(try await client.preparePrune(profileID: "clerk", filter: filter).sessions.map(\.id) == [Self.appleOrder])
        filter.olderThanDays = 1
        let all = try await client.preparePrune(profileID: "clerk", filter: filter)
        #expect(Set(all.sessions.map(\.id)) == [Self.pearOrder, Self.appleOrder])
        let result = try await client.prune(reviewed: all)
        #expect(result.deleted == 2 && Set(deletions(scripted)) == [Self.pearOrder, Self.appleOrder])
        // A filter the Gateway's list can't answer is refused, never read as "everything".
        filter.titleContains = "order"
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            try await client.preparePrune(profileID: "clerk", filter: filter)
        }
    }

    /// Hermes leaves pinned chats out of both.
    @Test func aPinnedChatIsNeverPrunedNorDeletedAsEmpty() async throws {
        let pinned: Object = ["pinned": .boolean(true)]
        let (scripted, client) = try chats(change: [Self.pearOrder: pinned, Self.blankOne: pinned])
        #expect(try await client.preparePrune(profileID: "clerk", filter: .init()).sessions.isEmpty)
        let empty = try await client.prepareEmptyDelete(profileID: "clerk")
        #expect(empty.count == 1)
        _ = try await client.deleteEmpty(reviewed: empty)
        #expect(deletions(scripted) == [Self.blankTwo])
        // Someone who picks one still deletes it.
        let review = try await client.prepareBulkDelete(profileID: "clerk", sessionIDs: [Self.pearOrder])
        #expect(try await client.deleteBulk(reviewed: review).deleted == 1)
    }

    /// Deleting a chat deletes its worktree and its branch, pushed or not: OpenClaw has no way to keep them.
    @Test func aChatWithAWorktreeIsNeverPrunedAndItsDeleteNamesTheBranch() async throws {
        let tree: Object = ["worktreeState": .string("removed-snapshot"), "worktree": .object([
            "id": .string("10b7db4a-fa67-49aa-8762-32761397de05"), "branch": .string("openclaw/pear-work"),
            "repoRoot": .string("/home/sample/orchard"), "canonicalWorkspaceDir": .string("/home/sample/orchard")])]
        var nothingLeft = tree
        nothingLeft["worktreeState"] = .string("removed-fresh")
        let (scripted, client) = try chats(change: [Self.pearOrder: tree, Self.blankOne: tree, Self.appleOrder: nothingLeft])
        #expect(try await client.preparePrune(profileID: "clerk", filter: .init()).sessions.isEmpty)
        #expect(try await client.prepareEmptyDelete(profileID: "clerk").count == 1)
        let review = try await client.prepareBulkDelete(profileID: "clerk", sessionIDs: [Self.pearOrder, Self.appleOrder])
        #expect(review.sessions.map(\.worktreeBranch) == ["openclaw/pear-work", nil])
        #expect(try await client.deleteBulk(reviewed: review).deleted == 2)
        #expect(deletions(scripted) == [Self.pearOrder, Self.appleOrder])
    }

    /// The bot's OpenClaw main chat: the Gateway never deletes it.
    @Test func theBotsMainChatNeverStopsACleanUp() async throws {
        let main: Object = ["key": .string("agent:clerk:main"), "isMain": .boolean(true), "classification": .string("main")]
        let (_, blank) = try chats(change: [Self.blankOne: main])
        let empty = try await blank.prepareEmptyDelete(profileID: "clerk")
        #expect(empty.count == 1)
        #expect(try await blank.deleteEmpty(reviewed: empty).deleted == 1)
        let (scripted, client) = try chats(change: [Self.pearOrder: main])
        #expect(try await client.preparePrune(profileID: "clerk", filter: .init()).sessions.isEmpty)
        // Picked by hand, it is refused by name before any chat beside it goes.
        let before = deletions(scripted)
        let review = try await client.prepareBulkDelete(profileID: "clerk", sessionIDs: [Self.appleOrder, Self.pearOrder])
        let words = try await refusal { try await client.deleteBulk(reviewed: review) }
        #expect(words == "“Main Chat” is the bot's main chat and can't be deleted. Take it out of the selection")
        #expect(deletions(scripted) == before)
        #expect(try await client.statistics(profileID: "clerk").total == 5)
    }

    /// A chat that starts to work between the review and its turn.
    @Test func aDeleteThatStopsPartWaySaysHowFarItWent() async throws {
        let (scripted, client) = try chats(busy: Self.pearOrder)
        let review = try await client.prepareBulkDelete(profileID: "clerk", sessionIDs: [Self.appleOrder, Self.pearOrder, Self.blankOne])
        let words = try await refusal { try await client.deleteBulk(reviewed: review) }
        #expect(words == "1 of 3 chats deleted. “pear order” and what came after it stay: it is still working. Try again in a moment")
        #expect(deletions(scripted) == [Self.appleOrder, Self.pearOrder])
        #expect(try await client.statistics(profileID: "clerk").total == 4)
    }

    /// What the page shows then: the reason, the list as it is now, and no review of chats that are gone.
    @Test func cleanUpChatsShowsTheReasonAndTheListAsItIsNow() async throws {
        let (_, client) = try chats(busy: Self.pearOrder)
        let store = SessionMaintenanceStore(hostName: "Office", profileID: "clerk", client: client)
        await store.load()
        store.selectedSessionIDs = [Self.appleOrder, Self.pearOrder]
        await store.prepareBulkDelete()
        #expect(store.bulkReview?.sessions.count == 2)
        await store.deleteReviewedBulk()
        #expect(store.errorMessage == "1 of 2 chats deleted. “pear order” and what came after it stay: it is still working. Try again in a moment.")
        #expect(store.bulkReview == nil && store.sessions.count == 4 && store.selectedSessionIDs == [Self.pearOrder])
    }

    private func refusal(_ work: () async throws -> some Any) async throws -> String? {
        let error = await #expect(throws: DirectHermesError.self) { _ = try await work() }
        guard case .rpcRejected(4030, let message) = error, message.openClaw else { Issue.record("not a refusal"); return nil }
        return message.text
    }

    private static let needsManage = "Deleting a chat that isn't archived needs this computer added with Manage this Gateway on"

    @Test func aPairingWithoutManageIsToldWhyBeforeAnyChatIsDeleted() async throws {
        let (scripted, client) = try chats(scopes: Array(Self.admin.dropLast()))
        let review = try await client.prepareEmptyDelete(profileID: "clerk")
        #expect(try await refusal { try await client.deleteEmpty(reviewed: review) } == Self.needsManage)
        // One of the two could go. Half a selection never does.
        let mixed = try await client.prepareBulkDelete(profileID: "clerk", sessionIDs: [Self.appleOrder, Self.pearOrder])
        #expect(try await refusal { try await client.deleteBulk(reviewed: mixed) } == Self.needsManage)
        #expect(deletions(scripted).isEmpty)
        #expect(try await client.statistics(profileID: "clerk").total == 5)
        #expect(try await refusal {
            try await scripted.gateway.rpc("session.delete", ["session_id": .string(Self.pearOrder), "profile": .string("clerk")])
        } == Self.needsManage)
    }

    /// Clean up chats asks before it shows a delete that this pairing can't do.
    @Test func cleanUpChatsKnowsWhatThePairingMayDelete() async throws {
        let (_, ordinary) = try chats(scopes: Array(Self.admin.dropLast()))
        let (_, managing) = try chats()
        #expect(try await ordinary.statistics(profileID: "clerk").deletesArchivedOnly)
        #expect(try await !managing.statistics(profileID: "clerk").deletesArchivedOnly)
    }

    /// OpenClaw takes the delete of an archived chat from any pairing that may write (`archivedOnly`).
    @Test func aPairingWithoutManageDeletesAnArchivedChat() async throws {
        let (scripted, client) = try chats(scopes: Array(Self.admin.dropLast()))
        let review = try await client.prepareBulkDelete(profileID: "clerk", sessionIDs: [Self.appleOrder])
        #expect(try await client.deleteBulk(reviewed: review).verifiedAbsentIDs == [Self.appleOrder])
        #expect(scripted.calls.last { $0.method == "sessions.delete" }?.params["archivedOnly"] == .boolean(true))
        #expect(try await client.statistics(profileID: "clerk").total == 4)
    }

    // MARK: A chat's Files

    /// `sessions.list` rows of two chats of one bot: one that works in a project folder, one in the
    /// bot's own workspace (its row names no folder).
    static let fileChats = #"""
    [{"key":"agent:helper:bighelp:f38c735a-5826-4996-89c4-94ebb9081306","sessionModelRevision":"0cg9QmAJuel4Cuan5bfXPCG8YTwZqfqZY3ib4Auxt60","visibility":"shared","spawnedCwd":"/home/sample/orchard","workspaceDir":"/home/sample/orchard","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"}},"createdAt":1798514659249,"kind":"direct","classification":"direct","agentId":"helper","isMain":false,"isDock":false,"isBackground":false,"displayName":"project chat","hasMessages":false,"chatType":"direct","updatedAt":1798514659249,"archived":false,"pinned":false,"sidebarRoot":false,"unread":false,"sessionId":"50cfe873-bcfc-4f24-af94-39a476cd5d4b","lifecycleRevision":"eb778a39-bbdc-4c0c-8661-284082d97cdc","thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"snapshotAt":1798515385502,"totalTokens":0,"totalTokensFresh":true,"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":[],"hasActiveRun":false,"activeRunIds":[],"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null},{"key":"agent:helper:bighelp:1c420edd-e431-4077-a0a0-244a5cef624f","sessionModelRevision":"bCBaaXYu3MXflHdGjm99hdmNinuTnn-6T6KZAKLE2NQ","visibility":"shared","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"}},"createdAt":1798514659098,"kind":"direct","classification":"direct","agentId":"helper","isMain":false,"isDock":false,"isBackground":false,"displayName":"files chat 2","hasMessages":false,"chatType":"direct","updatedAt":1798514659098,"archived":false,"pinned":false,"sidebarRoot":false,"unread":false,"sessionId":"cc7b307b-4825-459e-8a05-2792cccd9ae2","lifecycleRevision":"d8e8f842-ad2e-4c4f-8c8a-8d5952ab29d6","thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"snapshotAt":1798515385502,"totalTokens":0,"totalTokensFresh":true,"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":[],"hasActiveRun":false,"activeRunIds":[],"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null}]
    """#
    static let projectKey = "agent:helper:bighelp:f38c735a-5826-4996-89c4-94ebb9081306"
    static let plainKey = "agent:helper:bighelp:1c420edd-e431-4077-a0a0-244a5cef624f"
    static let projectTop = #"{"sessionKey":"agent:helper:bighelp:f38c735a-5826-4996-89c4-94ebb9081306","root":"/home/sample/orchard","gitCheckout":false,"files":[],"browser":{"path":"","entries":[{"path":"src","name":"src","kind":"directory","updatedAtMs":1798514638105},{"path":"dot.png","name":"dot.png","kind":"file","size":70,"updatedAtMs":1798514638105},{"path":"README.md","name":"README.md","kind":"file","size":34,"updatedAtMs":1798514638105}]}}"#
    static let projectSource = #"{"sessionKey":"agent:helper:bighelp:f38c735a-5826-4996-89c4-94ebb9081306","root":"/home/sample/orchard","gitCheckout":false,"files":[],"browser":{"path":"src","parentPath":"","entries":[{"path":"src/main.txt","name":"main.txt","kind":"file","size":12,"updatedAtMs":1798514638105}]}}"#
    /// A folder that is not there: the same answer, without `browser`.
    static let projectNoFolder = #"{"sessionKey":"agent:helper:bighelp:f38c735a-5826-4996-89c4-94ebb9081306","root":"/home/sample/orchard","gitCheckout":false,"files":[]}"#
    static let projectReadme = ##"{"sessionKey":"agent:helper:bighelp:f38c735a-5826-4996-89c4-94ebb9081306","root":"/home/sample/orchard","file":{"path":"README.md","name":"README.md","kind":"read","workspacePath":"README.md","missing":false,"size":34,"updatedAtMs":1798514638105,"mimeType":"text/plain","contentEncoding":"utf8","previewKind":"text","content":"# Orchard app\n\nA made-up project.\n","hash":"cfe3d36351080a7143df29001a807151877bc882b44fd3304a93539012ca3cdd"}}"##
    static let projectPicture = #"{"sessionKey":"agent:helper:bighelp:f38c735a-5826-4996-89c4-94ebb9081306","root":"/home/sample/orchard","file":{"path":"dot.png","name":"dot.png","kind":"read","workspacePath":"dot.png","missing":false,"size":70,"updatedAtMs":1798514638105,"mimeType":"image/png","contentEncoding":"base64","previewKind":"image","content":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="}}"#
    static let projectSaved = #"{"sessionKey":"agent:helper:bighelp:f38c735a-5826-4996-89c4-94ebb9081306","root":"/home/sample/orchard","file":{"path":"README.md","workspacePath":"README.md","name":"README.md","kind":"modified","missing":false,"size":23,"updatedAtMs":1798514659619,"hash":"665b4401240af11798d763bc2bed4f0702cf561bd94e77c4a137256b9ed4ed92"}}"#
    static let plainNotes = ##"{"sessionKey":"agent:helper:bighelp:1c420edd-e431-4077-a0a0-244a5cef624f","root":"/home/sample/workspace-helper","file":{"path":"notes.md","name":"notes.md","kind":"read","workspacePath":"notes.md","missing":false,"size":39,"updatedAtMs":1798514638083,"mimeType":"text/plain","contentEncoding":"utf8","previewKind":"text","content":"# Stock notes\n\nTwelve crates of pears.\n","hash":"58f4b25feae1a6f219e2f3309dcd2deacd49354b6df5fa438524dd262acf5e96"}}"##
    static let plainSaved = #"{"sessionKey":"agent:helper:bighelp:1c420edd-e431-4077-a0a0-244a5cef624f","root":"/home/sample/workspace-helper","file":{"path":"notes.md","workspacePath":"notes.md","name":"notes.md","kind":"modified","missing":false,"size":41,"updatedAtMs":1798514659167,"hash":"f0d9f9aaf080a7d74f42b62ecc9eae2ee74a2bbc6789b8365023968c83e3b817"}}"#
    static let workspacePicture = #"{"agentId":"helper","file":{"path":"dot.png","name":"dot.png","size":70,"updatedAtMs":1798514638105,"mimeType":"image/png","encoding":"base64","content":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="}}"#
    static let fileGone = #"{"code":"INVALID_REQUEST","message":"session file not found","details":{"type":"session_file_not_found","path":"nope.md"}}"#
    static let fileChanged = #"{"code":"INVALID_REQUEST","message":"session file changed since it was read","details":{"type":"session_file_conflict","path":"notes.md","currentHash":"58f4b25feae1a6f219e2f3309dcd2deacd49354b6df5fa438524dd262acf5e96"}}"#

    /// The bot `helper` with its two chats listed, and the app's own client for a chat's Files.
    private func files(scopes: [String] = admin) async throws -> (OpenClawScriptedGateway, DirectHermesWorkspaceClient, WorkspaceOwner) {
        let scripted = try OpenClawScriptedGateway(methods: [
            "sessions.files.list", "sessions.files.get", "sessions.files.set", "agents.workspace.list", "agents.workspace.get",
        ], scopes: scopes)
        scripted.agents = [.object(["id": .string("main"), "workspace": .string("/home/sample/workspace")]),
                           .object(["id": .string("helper"), "workspace": .string("/home/sample/workspace-helper")])]
        scripted.answer = { [unowned scripted] method, params in
            let project = params["sessionKey"] == .string(Self.projectKey)
            switch (method, params["path"]?.string) {
            case ("sessions.list", _): return .object(["hasMore": .boolean(false), "sessions": try OpenClawScriptedGateway.json(Self.fileChats)])
            case ("sessions.files.list", nil), ("sessions.files.list", ""): return try OpenClawScriptedGateway.json(Self.projectTop)
            case ("sessions.files.list", "src"): return try OpenClawScriptedGateway.json(Self.projectSource)
            case ("sessions.files.list", _): return try OpenClawScriptedGateway.json(Self.projectNoFolder)
            case ("sessions.files.get", "README.md") where project: return try OpenClawScriptedGateway.json(Self.projectReadme)
            case ("sessions.files.get", "dot.png") where project: return try OpenClawScriptedGateway.json(Self.projectPicture)
            case ("sessions.files.get", "notes.md") where !project: return try OpenClawScriptedGateway.json(Self.plainNotes)
            case ("sessions.files.get", _): throw try scripted.refusal(Self.fileGone)
            case ("sessions.files.set", let path):
                if !scopes.contains("operator.admin") { throw try scripted.refusal(Self.needsAdmin) }
                let read = try #require(try OpenClawScriptedGateway.json(project ? Self.projectReadme : Self.plainNotes).object?["file"]?.object)
                guard path == read["path"]?.string else { throw try scripted.refusal(Self.fileGone) }
                guard params["expectedHash"] == read["hash"] else { throw try scripted.refusal(Self.fileChanged) }
                return try OpenClawScriptedGateway.json(project ? Self.projectSaved : Self.plainSaved)
            case ("agents.workspace.get", "dot.png"): return try OpenClawScriptedGateway.json(Self.workspacePicture)
            default: throw DirectHermesError.invalidResponse
            }
        }
        let host = try OpenClawAdaptedHost(scripted)
        let owner = host.owner
        // The app lists a bot's chats before a chat's Files can open.
        _ = try await scripted.gateway.rpc("session.list", ["profile": .string("helper")])
        return (scripted, DirectHermesWorkspaceClient(rpc: host, http: host, owner: owner,
                                                      capabilities: .disconnected, currentOwner: { owner }), owner)
    }

    private func names(_ listing: JSON) -> [String] {
        (listing.object?["entries"]?.array ?? []).compactMap { row in
            guard let entry = row.object, let path = entry["path"]?.string else { return nil }
            return path + (entry["isDirectory"] == .boolean(true) ? "/" : "")
        }
    }

    @Test func aChatInAProjectFolderShowsThatFoldersFiles() async throws {
        let (scripted, client, owner) = try await files()
        let folder = try #require(scripted.gateway.sessions.values.first { $0.key == Self.projectKey }?.summary["cwd"]?.string)
        #expect(folder == "/home/sample/orchard")
        let top = try await client.listFolder(path: folder, profileID: "helper", owner: owner)
        #expect(names(top) == ["/home/sample/orchard/src/", "/home/sample/orchard/dot.png", "/home/sample/orchard/README.md"])
        let inner = try await client.listFolder(path: "/home/sample/orchard/src", profileID: "helper", owner: owner)
        #expect(names(inner) == ["/home/sample/orchard/src/main.txt"])
        let text = try await client.readTextFile(path: "/home/sample/orchard/README.md", profileID: "helper", owner: owner)
        #expect(text.object?["text"] == .string("# Orchard app\n\nA made-up project.\n") && text.object?["binary"] == .boolean(false))
        let asked = scripted.calls.filter { $0.method.hasPrefix("sessions.files.") }
        #expect(asked.allSatisfy { $0.params["sessionKey"] == .string(Self.projectKey) && $0.params["agentId"] == .string("helper") })
        #expect(asked.compactMap { $0.params["path"]?.string } == ["", "src", "README.md"])
        // A folder that is not there says so; it is never read as empty.
        await #expect(throws: WorkspaceClientError.rejected(code: "ENOENT")) {
            try await client.listFolder(path: "/home/sample/orchard/nope", profileID: "helper", owner: owner)
        }
    }

    @Test func picturesOpenInAChatsFilesAndTheBotsOwnFolderIsWhereItStarts() async throws {
        let (scripted, client, owner) = try await files()
        let start = try await client.defaultFolder(profileID: "helper", owner: owner)
        #expect(start.object?["cwd"] == .string("/home/sample/workspace-helper"))
        for path in ["/home/sample/orchard/dot.png", "/home/sample/workspace-helper/dot.png"] {
            let answer = try await client.readFileDataURL(path: path, profileID: "helper", owner: owner)
            let picture = try #require(answer.object?["dataUrl"]?.string.flatMap(HostPictureFile.data(fromDataURL:)))
            #expect(picture.count == 70 && picture.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        }
        // The project's picture came through its chat, the bot's own through its workspace.
        #expect(scripted.methods.suffix(2) == ["sessions.files.get", "agents.workspace.get"])
    }

    @Test func savingAMarkdownFileGoesThroughItsChatWithTheHashJustRead() async throws {
        let (scripted, client, owner) = try await files()
        let project = try await client.writeTextFile(path: "/home/sample/orchard/README.md", text: "# Orchard app\n\nEdited.\n",
                                                     profileID: "helper", owner: owner)
        #expect(project.object?["ok"] == .boolean(true))
        // A chat with no folder of its own works in the bot's workspace, so a file there saves through it.
        let plain = try await client.writeTextFile(path: "/home/sample/workspace-helper/notes.md", text: "# Stock notes\n",
                                                   profileID: "helper", owner: owner)
        #expect(plain.object?["ok"] == .boolean(true))
        let saves = scripted.calls.filter { $0.method == "sessions.files.set" }
        #expect(saves.map { $0.params["sessionKey"] } == [.string(Self.projectKey), .string(Self.plainKey)])
        #expect(saves.map { $0.params["expectedHash"] } == [
            .string("cfe3d36351080a7143df29001a807151877bc882b44fd3304a93539012ca3cdd"),
            .string("58f4b25feae1a6f219e2f3309dcd2deacd49354b6df5fa438524dd262acf5e96")])
        #expect(saves.map { $0.params["path"] } == [.string("README.md"), .string("notes.md")])
        // The Gateway makes no new file this way, and the adapter never sends a path outside a chat's folder.
        await #expect(throws: DirectHermesError.self) {
            try await client.writeTextFile(path: "/home/sample/orchard/nope.md", text: "x", profileID: "helper", owner: owner)
        }
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            try await client.writeTextFile(path: "/etc/hostname", text: "x", profileID: "helper", owner: owner)
        }
        #expect(scripted.calls.filter { $0.method == "sessions.files.set" }.count == 2)
    }

    // MARK: A bot's Files tab

    /// `agents.workspace.list` of a bot's folder, and what `agents.workspace.get` said of a song.
    static let folderTop = #"{"agentId":"helper","path":"","entries":[{"path":"Reports","name":"Reports","kind":"directory","updatedAtMs":1798525733476},{"path":"empty.txt","name":"empty.txt","kind":"file","size":0,"updatedAtMs":1798525733517},{"path":"notes.md","name":"notes.md","kind":"file","size":8,"updatedAtMs":1798525733428},{"path":"song.mp3","name":"song.mp3","kind":"file","size":200003,"updatedAtMs":1798525733517}],"totalEntries":4,"offset":0}"#
    static let folderReports = #"{"agentId":"helper","path":"Reports","parentPath":"","entries":[{"path":"Reports/plan.pdf","name":"plan.pdf","kind":"file","size":13,"updatedAtMs":1798525733428}],"totalEntries":1,"offset":0}"#
    static let folderNotes = ##"{"agentId":"helper","file":{"path":"notes.md","name":"notes.md","size":8,"updatedAtMs":1798525733428,"mimeType":"text/plain","encoding":"utf8","content":"# Notes\n"}}"##
    static let folderUnsupported = #"{"code":"INVALID_REQUEST","message":"workspace file is not UTF-8 text or a supported image","details":{"type":"workspace_file_unsupported","path":"song.mp3"}}"#
    static let chatGone = #"{"code":"INVALID_REQUEST","message":"Session \"agent:helper:bighelp:1c420edd-e431-4077-a0a0-244a5cef624f\" was not found."}"#

    /// The Files tab's own model over the adapter, for a bot whose chats are `chats`. No plugin is installed.
    private func filesTab(chats: String = fileChats) throws -> (OpenClawScriptedGateway, SimpleBotFilesModel, OpenClawBotFiles) {
        let scripted = try OpenClawScriptedGateway(methods: [
            "agents.workspace.list", "agents.workspace.get", "sessions.files.download",
        ])
        scripted.agents = [.object(["id": .string("main"), "workspace": .string("/home/sample/workspace")]),
                           .object(["id": .string("helper"), "workspace": .string("/home/sample/workspace-helper")])]
        scripted.answer = { [unowned scripted] method, params in
            switch (method, params["path"]?.string) {
            case ("sessions.list", _): return .object(["hasMore": .boolean(false), "sessions": try OpenClawScriptedGateway.json(chats)])
            case ("agents.workspace.list", ""): return try OpenClawScriptedGateway.json(Self.folderTop)
            case ("agents.workspace.list", "Reports"): return try OpenClawScriptedGateway.json(Self.folderReports)
            case ("agents.workspace.get", "notes.md"): return try OpenClawScriptedGateway.json(Self.folderNotes)
            case ("agents.workspace.get", _): throw try scripted.refusal(Self.folderUnsupported)
            case ("sessions.files.download", let path?):
                let name = String(path.split(separator: "/").last ?? "")
                return .object(["filename": .string(name), "mimeType": .string("application/octet-stream"),
                    "url": .string("/api/artifacts/download/0136cc6b-a98f-4944-9a7e-d96a6e349c87/" + name.replacingOccurrences(of: ".", with: "-")),
                    "expiresAt": .string("2026-12-29T06:34:00.653Z")])
            default: throw DirectHermesError.invalidResponse
            }
        }
        scripted.gateway.downloadArtifact = { address, limit in
            #expect(limit == ChatAttachment.maximumAgentBytes)
            return Data(address.utf8)
        }
        scripted.gateway.downloadPart = { address, part, size in
            #expect(address.hasSuffix("/song-mp3") && size == 200_003)
            return Data(repeating: 7, count: part.count)
        }
        let host = try OpenClawAdaptedHost(scripted)
        let gateway = try #require(scripted.gateway)
        let source = SimpleBotHostFiles { .init(owner: host.owner, http: host, gateway: gateway) }
        return (scripted, SimpleBotFilesModel(agentID: "helper", source: source),
                OpenClawBotFiles(gateway: gateway, agentID: "helper", owner: host.owner, currentOwner: { host.owner }))
    }

    @Test func aBotsFilesTabOpensItsFilesThroughTheGateway() async throws {
        let (scripted, model, _) = try filesTab()
        await model.refresh()
        #expect(model.phase == .loaded && model.isAtTop)
        #expect(model.entries.map(\.name) == ["Reports", "empty.txt", "notes.md", "song.mp3"])
        let notes = try #require(model.entries.first { $0.name == "notes.md" })
        await model.open(notes)
        #expect(model.preview?.fileName == "notes.md" && model.notice == nil)
        // A song plays from its address. It is never read whole first.
        let song = try #require(model.entries.first { $0.name == "song.mp3" })
        await model.open(song)
        #expect(model.playback != nil)
        // The line under a sent file opens the tab at that file.
        await model.reveal(path: "/home/sample/workspace-helper/Reports/plan.pdf")
        #expect(model.locationTitle == "Reports" && model.preview?.fileName == "plan.pdf")
        await model.goUp()
        #expect(model.isAtTop)
        // Files came through the chat that works in the bot's folder, never the one in a project.
        let asked = scripted.calls.filter { $0.method == "sessions.files.download" }
        #expect(asked.map { $0.params["path"] } == [.string("notes.md"), .string("Reports/plan.pdf")])
        #expect(asked.allSatisfy { $0.params["sessionKey"] == .string(Self.plainKey) && $0.params["agentId"] == .string("helper") })
    }

    @Test func aSongPlaysInPartsFromOneAddressAndGetsANewOneWhenItRunsOut() async throws {
        let (scripted, model, folder) = try filesTab()
        await model.refresh()
        let song = try #require(model.entries.first { $0.name == "song.mp3" })
        #expect(try await folder.probeStream(song).acceptsByteRanges)
        for part in [0..<2, 199_000..<200_003] {
            let answer = try await folder.readMediaRange(song, range: part)
            #expect(answer.bytes.count == part.count && answer.totalByteCount == 200_003)
        }
        #expect(scripted.calls.filter { $0.method == "sessions.files.download" }.count == 1)
        var refusals = 1
        scripted.gateway.downloadPart = { _, part, _ in
            if refusals > 0 { refusals -= 1; throw DirectHermesError.invalidResponse }
            return Data(repeating: 7, count: part.count)
        }
        #expect(try await folder.readMediaRange(song, range: 0..<4).bytes.count == 4)
        #expect(scripted.calls.filter { $0.method == "sessions.files.download" }.count == 2)
        await #expect(throws: DirectHermesManagedFilesError.invalidPath) {
            try await folder.readMediaRange(song, range: 200_000..<200_004)
        }
    }

    @Test func aBotWithNoChatOpensTextAndSaysWhatTheRestNeeds() async throws {
        let (_, model, _) = try filesTab(chats: "[]")
        await model.refresh()
        await model.open(try #require(model.entries.first { $0.name == "notes.md" }))
        #expect(model.preview?.data == Data("# Notes\n".utf8))
        await model.reveal(path: "/home/sample/workspace-helper/Reports/plan.pdf")
        #expect(model.notice == "Start a chat with this bot first. Then plan.pdf opens here.")
        // A path out of the bot's folder is never sent.
        await model.reveal(path: "/home/sample/elsewhere/plan.pdf")
        #expect(model.locationTitle == "Reports" && model.notice != nil)
    }

    @Test func aFileOpensThroughAnotherChatWhenTheOneItKnewIsGone() async throws {
        let (scripted, model, _) = try filesTab()
        let answer = scripted.answer
        // A chat this connection read earlier, deleted on another device since.
        let rows = try #require(try OpenClawScriptedGateway.json(Self.fileChats).array)
        var gone = try #require(rows.first { $0.object?["key"] == .string(Self.plainKey) }?.object)
        gone["key"] = .string("agent:helper:bighelp:7eda8d26-836c-4a13-a466-9be12aca9eb2")
        gone["sessionId"] = .string("45c52cbd-e0d1-4729-a269-6ba23162a394")
        try scripted.gateway.remember(gone, profile: "helper").attached = true
        scripted.answer = { [unowned scripted] method, params in
            if method == "sessions.files.download", params["sessionKey"] == gone["key"] { throw try scripted.refusal(Self.chatGone) }
            return try answer(method, params)
        }
        await model.refresh()
        await model.open(try #require(model.entries.first { $0.name == "notes.md" }))
        #expect(model.preview?.fileName == "notes.md")
        let asked = scripted.calls.filter { $0.method == "sessions.files.download" }
        #expect(asked.map { $0.params["sessionKey"] } == [gone["key"], .string(Self.plainKey)])
    }

    @Test func aPairingWithoutManageIsToldWhyAFileWasNotSaved() async throws {
        let (_, client, owner) = try await files(scopes: Array(Self.admin.dropLast()))
        let refused = await #expect(throws: DirectHermesError.self) {
            try await client.writeTextFile(path: "/home/sample/orchard/README.md", text: "x", profileID: "helper", owner: owner)
        }
        guard case .rpcRejected(4030, let message) = refused else { Issue.record("not a refusal"); return }
        #expect(message.sentence == "OpenClaw said: Saving a file needs this computer added with Manage this Gateway on")
    }

    // MARK: Reactions

    static let reactionChat = #"""
    {"key":"agent:helper:bighelp:62260875-5a78-4488-bf3e-560db49ae903","sessionModelRevision":"aiCQjOY5uFtMPv8DoHaTYUUGauMibndEiV4tgQgH9V8","visibility":"shared","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"}},"createdAt":1798514724949,"kind":"direct","classification":"direct","agentId":"helper","isMain":false,"isDock":false,"isBackground":false,"displayName":"reaction chat","hasMessages":true,"chatType":"direct","updatedAt":1798514727978,"archived":false,"pinned":false,"sidebarRoot":false,"unread":true,"lastInteractionAt":1798514726956,"lastActivityAt":1798514727229,"sessionId":"f7767427-4907-4934-b99a-e7827677af3c","lifecycleRevision":"7dae8723-d9ee-4c23-bcd2-c9f04073acc4","systemSent":false,"abortedLastRun":false,"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"snapshotAt":1798515681929,"suppressErrorNotice":false,"totalTokensFresh":false,"placement":{"state":"local","generation":0,"createdAtMs":1798514725181,"updatedAtMs":1798514727278,"stateChangedAtMs":1798514725181},"activitySummary":{"state":"unavailable","canEnsure":true},"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":[],"hasActiveRun":false,"activeRunIds":[],"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null}
    """#
    static let reactionChatKey = "agent:helper:bighelp:62260875-5a78-4488-bf3e-560db49ae903"
    static let reactionChatID = "f7767427-4907-4934-b99a-e7827677af3c"
    /// `chat.history` messages: two questions and their answers.
    static let reactionMessages = ##"""
    [{"role":"user","content":"Reply with exactly FIRST_OK.","timestamp":1798514724986,"idempotencyKey":"3662def2-e925-47f5-9870-dc6297a40ca5:user","provenance":{"kind":"external_user"},"__openclaw":{"senderId":"gateway-owner","senderIdentity":{"type":"profile","id":"gateway-owner"},"transport":{"clients":[{"id":"gateway-client","mode":"ui","displayName":"Bighelp"}]},"chatRequestIdentity":"22a1b18d8e03263a4ec4355315b7ed077ff83fefd1680ee71510904a75c83b8e","modelSelection":{"provider":"fake","model":"fake-model"},"id":"8a92b794-bea6-4ddd-9398-2d1dd9c3d943","idempotencyKey":"3662def2-e925-47f5-9870-dc6297a40ca5:user","recordTimestampMs":1798514725015,"transcriptPosition":{"source":"NCkNd8pD0ZdYtGOhVWAUJHmTcWiSgggrSxzVYLVlGKA","rawSeq":1},"seq":1,"senderProfileAvatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"}},{"role":"assistant","content":[{"type":"text","text":"FIRST_OK"}],"api":"openai-completions","provider":"fake","model":"fake-model","usage":{"input":10,"output":1,"totalTokens":11,"cacheRead":0,"cacheWrite":0,"usageReport":{"state":"available"},"cacheTelemetry":{"state":"unavailable"},"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0},"contextUsage":{"state":"available","promptTokens":10,"totalTokens":11}},"stopReason":"stop","timestamp":1798514725469,"responseId":"chatcmpl-fake-4","__openclaw":{"runId":"3662def2-e925-47f5-9870-dc6297a40ca5","id":"8d9d26d7-494c-48e7-a4ec-46687149106e","recordTimestampMs":1798514725565,"transcriptPosition":{"source":"NCkNd8pD0ZdYtGOhVWAUJHmTcWiSgggrSxzVYLVlGKA","rawSeq":7},"seq":2}},{"role":"user","content":"Reply with exactly SECOND_OK.","timestamp":1798514725636,"idempotencyKey":"7ff081b3-c999-408e-8461-07b3a34d4da8:user","provenance":{"kind":"external_user"},"__openclaw":{"senderId":"gateway-owner","senderIdentity":{"type":"profile","id":"gateway-owner"},"transport":{"clients":[{"id":"gateway-client","mode":"ui","displayName":"Bighelp"}]},"chatRequestIdentity":"83235cb9aad6b70114937d44a50297a916eee1a458ce99b0a6524bbf6734343d","modelSelection":{"provider":"fake","model":"fake-model","previous":{"provider":"fake","model":"fake-model"}},"id":"d54b0571-8e7c-4e2d-86b1-3d1e7e25d07e","idempotencyKey":"7ff081b3-c999-408e-8461-07b3a34d4da8:user","recordTimestampMs":1798514725848,"transcriptPosition":{"source":"NCkNd8pD0ZdYtGOhVWAUJHmTcWiSgggrSxzVYLVlGKA","rawSeq":9},"seq":3,"senderProfileAvatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"}},{"role":"assistant","content":[{"type":"text","text":"SECOND_OK"}],"api":"openai-completions","provider":"fake","model":"fake-model","usage":{"input":10,"output":1,"totalTokens":11,"cacheRead":0,"cacheWrite":0,"usageReport":{"state":"available"},"cacheTelemetry":{"state":"unavailable"},"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0},"contextUsage":{"state":"available","promptTokens":10,"totalTokens":11}},"stopReason":"stop","timestamp":1798514726023,"responseId":"chatcmpl-fake-5","__openclaw":{"runId":"7ff081b3-c999-408e-8461-07b3a34d4da8","id":"7f917203-ee0c-42cc-ba62-84bf88a37955","recordTimestampMs":1798514726048,"transcriptPosition":{"source":"NCkNd8pD0ZdYtGOhVWAUJHmTcWiSgggrSxzVYLVlGKA","rawSeq":11},"seq":4}}]
    """##
    static let secondAnswer = "7f917203-ee0c-42cc-ba62-84bf88a37955"
    static let unknownMessage = #"{"code":"INVALID_REQUEST","message":"unknown message"}"#
    static let notAnEmoji = #"{"code":"INVALID_REQUEST","message":"one emoji grapheme is required"}"#
    /// What every device heard when a thumbs up was set on the second answer.
    static let reactionFrame = #"{"type":"event","event":"session.reaction","payload":{"sessionKey":"agent:helper:bighelp:62260875-5a78-4488-bf3e-560db49ae903","agentId":"helper","sessionId":"f7767427-4907-4934-b99a-e7827677af3c","messageId":"7f917203-ee0c-42cc-ba62-84bf88a37955","emoji":"👍","action":"added","actor":{"type":"human","id":"gateway-owner"},"reactions":[{"emoji":"👍","count":1,"identities":[{"id":"gateway-owner"}]}]}}"#

    /// A Gateway that keeps reactions as the real one did: each emoji once per message for the one
    /// identity every paired device has, answered with the whole list for that message.
    private func reactions(methods: [String] = ["session.reactions.set", "session.reactions.list"])
        throws -> (OpenClawScriptedGateway, OpenClawSession, DirectHermesSessionActions) {
        let scripted = try OpenClawScriptedGateway(methods: methods)
        let chat = try scripted.gateway.remember(try #require(try OpenClawScriptedGateway.json(Self.reactionChat).object),
                                                 profile: "helper")
        chat.attached = true
        var kept: [String: [String]] = [:]
        func summary(_ message: String) -> JSON {
            .array((kept[message] ?? []).map { .object(["emoji": .string($0), "count": .integer(1),
                "identities": .array([.object(["id": .string("gateway-owner")])])]) })
        }
        scripted.answer = { [unowned scripted] method, params in
            switch method {
            case "chat.history":
                return .object(["sessionKey": .string(Self.reactionChatKey), "sessionId": .string(Self.reactionChatID),
                                "messages": try OpenClawScriptedGateway.json(Self.reactionMessages), "hasMore": .boolean(false),
                                "totalMessages": .integer(4)])
            case "session.reactions.list":
                #expect(params == ["sessionKey": .string(Self.reactionChatKey)])
                return .object(["sessionId": .string(Self.reactionChatID),
                                "reactions": .object(Dictionary(uniqueKeysWithValues: kept.keys.map { ($0, summary($0)) }))])
            case "session.reactions.set":
                guard let message = params["messageId"]?.string, message == Self.secondAnswer,
                      params["sessionKey"] == .string(Self.reactionChatKey) else { throw try scripted.refusal(Self.unknownMessage) }
                guard let emoji = params["emoji"]?.string, emoji.count == 1, emoji.unicodeScalars.first?.properties.isEmoji == true
                else { throw try scripted.refusal(Self.notAnEmoji) }
                var list = kept[message] ?? []
                let had = list.contains(emoji)
                if params["remove"] == .boolean(true) { list.removeAll { $0 == emoji } } else if !had { list.append(emoji) }
                kept[message] = list.isEmpty ? nil : list
                let unchanged = had != (params["remove"] == .boolean(true))
                return .object(["messageId": .string(message), "reactions": summary(message), "mirror": .object([
                    "status": .string("skipped"),
                    "reason": .string(unchanged ? "reaction already in that state"
                                      : "assistant reply has no persisted delivered channel message id")])])
            default: throw DirectHermesError.invalidResponse
            }
        }
        let host = try OpenClawAdaptedHost(scripted)
        let actions = DirectHermesSessionActions(profile: "helper", authority: {
            .init(rpc: host, runtimeSessionID: Self.reactionChatID, storedSessionID: Self.reactionChatID,
                  isRunning: false, canMutate: true, isCurrent: { true })
        })
        return (scripted, chat, actions)
    }

    private func sets(_ scripted: OpenClawScriptedGateway) -> [String] {
        scripted.calls.filter { $0.method == "session.reactions.set" }.map {
            ($0.params["remove"] == .boolean(true) ? "-" : "+") + ($0.params["emoji"]?.string ?? "")
        }
    }

    @Test func aReactionIsSavedOnTheMessageAndANewOneTakesItsPlace() async throws {
        let (scripted, _, actions) = try reactions()
        let first = try await actions.setReaction(target: .row(4), emoji: "👍", author: .user)
        #expect(first.rowID == 4 && first.reactions.map(\.emoji) == ["👍"] && first.reactions.map(\.author) == ["user"])
        // Hermes keeps one tapback per person on a message; the Gateway keeps each emoji.
        let second = try await actions.setReaction(target: .row(4), emoji: "❤️", author: .user)
        #expect(second.reactions.map(\.emoji) == ["❤️"])
        let cleared = try await actions.setReaction(target: .row(4), emoji: nil, author: .user)
        #expect(cleared.rowID == 4 && cleared.reactions.isEmpty)
        #expect(sets(scripted) == ["+👍", "+❤️", "-👍", "-❤️"])
        #expect(scripted.calls.filter { $0.method == "session.reactions.set" }.allSatisfy {
            $0.params["messageId"] == .string(Self.secondAnswer) && $0.params["sessionKey"] == .string(Self.reactionChatKey)
        })
    }

    @Test func theNewestAnswerTakesAReactionBeforeTheChatIsReadAgain() async throws {
        let (_, _, actions) = try reactions()
        let result = try await actions.setReaction(target: .newest(role: .assistant), emoji: "👍", author: .user)
        #expect(result.rowID == 4 && result.reactions.map(\.emoji) == ["👍"])
        // The newest question has another entry, which this Gateway script does not know.
        await #expect(throws: DirectHermesError.self) {
            try await actions.setReaction(target: .newest(role: .user), emoji: "👍", author: .user)
        }
        await #expect(throws: DirectHermesError.self) { try await actions.setReaction(target: .row(40), emoji: "👍", author: .user) }
    }

    @Test func aChatReadAgainShowsItsSavedReactions() async throws {
        let (scripted, _, actions) = try reactions()
        _ = try await actions.setReaction(target: .row(4), emoji: "👍", author: .user)
        let reread = try await scripted.gateway.rpc("session.history", ["session_id": .string(Self.reactionChatID)])
        let rows = try #require(reread.object?["messages"]?.array).map { try DirectHermesHistoryRow($0, sessionID: Self.reactionChatID) }
        #expect(rows.map(\.id) == [1, 2, 3, 4])
        #expect(rows.map { $0.savedReactions.map(\.emoji) } == [[], [], [], ["👍"]])
        #expect(rows[3].savedReactions.first?.author == .user)
    }

    @Test func aReactionSetOnAnotherDeviceReachesTheOpenChat() async throws {
        let (scripted, chat, _) = try reactions()
        // Nothing is said for a message the app has not read: a reread shows it.
        #expect(try scripted.events(Self.reactionFrame).isEmpty)
        _ = try await scripted.gateway.rpc("session.history", ["session_id": .string(Self.reactionChatID)])
        let event = try #require(try scripted.events(Self.reactionFrame).first)
        let reaction = try DirectHermesMessageReaction(event: event)
        #expect(event.sessionID == Self.reactionChatID && reaction.rowID == 4 && reaction.role == "assistant")
        #expect(reaction.reactions.map(\.emoji) == ["👍"] && reaction.reactions.map(\.author) == ["user"])
        chat.attached = false
        #expect(try scripted.events(Self.reactionFrame).isEmpty)
    }

    @Test func aGatewayWithoutReactionsHidesThemAsAnOldHermesDoes() async throws {
        let (scripted, _, actions) = try reactions(methods: [])
        await #expect(throws: DirectHermesError.rpcRejected(code: -32601)) {
            try await actions.setReaction(target: .row(4), emoji: "👍", author: .user)
        }
        let reread = try await scripted.gateway.rpc("session.history", ["session_id": .string(Self.reactionChatID)])
        #expect(reread.object?["messages"]?.array?.count == 4)
        #expect(scripted.methods == ["chat.history"])
    }

    // MARK: A chat's controls page

    /// `tools.effective` for the chat, cut to the first two tools of each group and the first three
    /// access rows. The Gateway listed 45 built-in and 14 connected tools.
    static let chatTools = #"""
    {"agentId":"helper","profile":"full","groups":[{"id":"core","label":"Built-in tools","source":"core","tools":[{"id":"agents_list","source":"core","label":"Agents","description":"List configured agent ids with name/model/runtime metadata, allowed as `sessions_spawn(runtime:\"subagent\")` targets."},{"id":"apply_patch","source":"core","label":"Apply Patch","description":"Patch one/many files. Input requires *** Begin Patch and *** End Patch."}]},{"id":"plugin","label":"Connected tools","source":"plugin","tools":[{"id":"browser","source":"plugin","pluginId":"browser","label":"Browser","description":"Control the browser via OpenClaw's browser control server. Available actions: doctor, status, start, stop, profiles,..."},{"id":"canvas","source":"plugin","pluginId":"canvas","label":"Canvas","description":"Present, hide, or navigate the widget panel on a paired macOS node."}]}],"toolAccess":{"checked":"live-session","profiles":[],"tools":[{"id":"ls","status":"available","reasons":[]},{"id":"read","status":"available","reasons":[]},{"id":"write","status":"available","reasons":[]}]}}
    """#
    static let secondQuestion = "d54b0571-8e7c-4e2d-86b1-3d1e7e25d07e"
    static let rewound = #"{"editorText":"Reply with exactly SECOND_OK."}"#

    /// The controls page's own calls, for the chat whose history the reaction tests hold.
    private func controls(scopes: [String] = admin, row: String = reactionChat)
        throws -> (OpenClawScriptedGateway, DirectHermesSessionActions) {
        let scripted = try OpenClawScriptedGateway(methods: ["sessions.describe", "sessions.rewind", "tools.effective"], scopes: scopes)
        let recorded = try #require(try OpenClawScriptedGateway.json(row).object)
        let chat = try scripted.gateway.remember(recorded, profile: recorded["agentId"] == .string("main") ? "default" : "helper")
        chat.attached = true
        var messages = try #require(try OpenClawScriptedGateway.json(Self.reactionMessages).array)
        scripted.answer = { [unowned scripted] method, params in
            switch method {
            case "sessions.describe": return .object(["session": .object(recorded)])
            case "tools.effective":
                #expect(params == ["sessionKey": .string(chat.key), "agentId": recorded["agentId"] ?? .null])
                return try OpenClawScriptedGateway.json(Self.chatTools)
            case "chat.history":
                return .object(["sessionKey": .string(chat.key), "sessionId": .string(chat.id), "messages": .array(messages),
                                "hasMore": .boolean(false), "totalMessages": .integer(messages.count)])
            case "sessions.rewind":
                if !scopes.contains("operator.admin") { throw try scripted.refusal(Self.needsAdmin) }
                #expect(params == ["sessionKey": .string(chat.key), "entryId": .string(Self.secondQuestion)])
                messages.removeLast(2)
                return try OpenClawScriptedGateway.json(Self.rewound)
            default: throw DirectHermesError.invalidResponse
            }
        }
        let host = try OpenClawAdaptedHost(scripted)
        return (scripted, DirectHermesSessionActions(profile: chat.profile, authority: {
            .init(rpc: host, runtimeSessionID: chat.id, storedSessionID: chat.id, isRunning: false, canMutate: true, isCurrent: { true })
        }))
    }

    @Test func theControlsPageReadsTheChatsContextAndTools() async throws {
        // A chat the Gateway has an estimate for: the row OpenClawBackgroundWorkTests recorded.
        let (_, measured) = try controls(row: OpenClawBackgroundWorkTests.working)
        let context = try await measured.contextBreakdown()
        #expect(context.contextUsed == 17_255 && context.contextMax == 120_000 && context.contextPercent == 14)
        #expect(context.contextEstimated && context.model == "fake-model")
        #expect(context.categories.map(\.tokens) == [17_255])
        // The Gateway dropped its estimate for this chat: the row hides, as for an old Hermes.
        let (_, plain) = try controls()
        await #expect(throws: DirectHermesError.rpcRejected(code: -32601)) { try await plain.contextBreakdown() }
        let tools = try await plain.toolsets().toolsets
        #expect(tools.map(\.name) == ["Built-in tools", "Connected tools"])
        #expect(tools.map(\.toolCount) == [2, 2] && tools.allSatisfy(\.enabled))
    }

    @Test func undoTakesBackTheLatestMessageAndItsAnswer() async throws {
        let (scripted, actions) = try controls()
        let before = try await scripted.gateway.rpc("session.history", ["session_id": .string(Self.reactionChatID)])
        let result = try await actions.undo()
        #expect(result.removed == 2)
        // The page shows what the chat holds now, read back strictly: a count and that many messages.
        let left = try #require(result.readback?.history)
        #expect(left.count == left.messages.count && left.count == (before.object?["messages"]?.array?.count ?? 0) - 2)
        #expect(scripted.calls.filter { $0.method == "sessions.rewind" }.count == 1)
        let (limited, standard) = try controls(scopes: Array(Self.admin.dropLast()))
        let refused = await #expect(throws: DirectHermesError.self) { try await standard.undo() }
        guard case .rpcRejected(4030, let message) = refused else { Issue.record("not a refusal"); return }
        #expect(message.sentence == "OpenClaw said: Undo needs this computer added with Manage this Gateway on")
        #expect(limited.calls.filter { $0.method == "sessions.rewind" }.count == 1)
    }

    @Test func partsOfTheControlsPageWithNoGatewayCallAnswerAsMissing() async throws {
        let (scripted, actions) = try controls()
        await #expect(throws: DirectHermesError.rpcRejected(code: -32601)) { try await actions.readControl() }
        await #expect(throws: DirectHermesError.rpcRejected(code: -32601)) { try await actions.rollbacks() }
        await #expect(throws: DirectHermesError.rpcRejected(code: -32601)) { try await actions.delegationStatus() }
        await #expect(throws: DirectHermesError.rpcRejected(code: -32601)) { try await actions.save() }
        #expect(scripted.methods.isEmpty)
    }

    // MARK: Teamwork

    /// `config.patch` after turning agent-to-agent messages off. The config path is made up.
    static let teamworkSaved = #"{"ok":true,"path":"/home/sample/openclaw.json","hash":"hmac-sha256:v1:DOZxPr-LAyNWq8vqz1e2CK9FKJliX8soIEF5XdqRWh4","changedPaths":["tools.agentToAgent.enabled"],"sentinel":{"persisted":true,"payload":{"kind":"config-patch","status":"ok","ts":1798514799753,"message":null,"doctorHint":"Recommended follow-up: run openclaw doctor --non-interactive in a terminal or approvals-capable OpenClaw surface.","stats":{"mode":"config.patch","root":"/home/sample/openclaw.json","requiresRestart":false}}}}"#

    /// A Gateway whose config holds what `tools` says. `config.get` is cut to the fields the adapter
    /// reads: an admin pairing sees `tools.agentToAgent`, any other pairing gets a view without it.
    private func team(tools: String = #"{"web":{"search":{}}}"#, scopes: [String] = admin) throws -> OpenClawScriptedGateway {
        let scripted = try OpenClawScriptedGateway(methods: ["config.get", "config.patch"], scopes: scopes)
        scripted.agents = try #require(try OpenClawScriptedGateway.json(Self.roster).array)
        var policy = try #require(try OpenClawScriptedGateway.json(tools).object)
        var revision = 1
        scripted.answer = { [unowned scripted] method, params in
            switch method {
            case "config.get":
                var shown = policy
                if !scopes.contains("operator.admin") { shown["agentToAgent"] = nil }
                let hash = JSON.string("hmac-sha256:v1:revision-\(revision)")
                return .object(["exists": .boolean(true), "valid": .boolean(true), "hash": hash, "configRevisionHash": hash,
                                "appliedConfigHash": hash, "config": .object(["tools": .object(shown)])])
            case "config.patch":
                if !scopes.contains("operator.admin") { throw try scripted.refusal(Self.needsAdmin) }
                #expect(params["baseHash"] == .string("hmac-sha256:v1:revision-\(revision)") && params["response"] == .string("summary"))
                let raw = try #require(params["raw"]?.string)
                let change = try #require(try OpenClawScriptedGateway.json(raw).object)
                #expect(Array(change.keys) == ["tools"] && change["tools"]?.object?.keys.map { $0 } == ["agentToAgent"])
                var current = policy["agentToAgent"]?.object ?? [:]
                for (key, value) in change["tools"]?.object?["agentToAgent"]?.object ?? [:] { current[key] = value }
                policy["agentToAgent"] = .object(current)
                revision += 1
                return try OpenClawScriptedGateway.json(Self.teamworkSaved)
            default: throw DirectHermesError.invalidResponse
            }
        }
        return scripted
    }

    @Test func teamworkIsTheGatewaysAgentToAgentSetting() async throws {
        let scripted = try team()
        // The Gateway lets bots message each other unless that is turned off.
        var status = try TeamworkStatus(json: try await scripted.gateway.team(["agentId": .string("default")]))
        #expect(status.enabled && status.agents.map(\.id) == ["default", "spare", "tidy"])
        #expect(status.agents.map(\.name) == ["Main", "spare", "tidy"])
        #expect(status.reached == ["default", "spare", "tidy"] && status.failed.isEmpty && status.peers.isEmpty)
        #expect(!scripted.methods.contains("config.patch"))
        status = try TeamworkStatus(json: try await scripted.gateway.team(["agentId": .string("default"), "enabled": .boolean(false)]))
        #expect(!status.enabled && status.reached.isEmpty)
        status = try TeamworkStatus(json: try await scripted.gateway.team(["agentId": .string("default"), "enabled": .boolean(true)]))
        #expect(status.enabled && status.reached.count == 3)
        let saves = scripted.calls.filter { $0.method == "config.patch" }.compactMap { $0.params["raw"]?.string }
        #expect(saves == [#"{"tools":{"agentToAgent":{"enabled":false}}}"#, #"{"tools":{"agentToAgent":{"enabled":true}}}"#])
    }

    @Test func teamworkReachesOnlyTheBotsTheGatewayAllows() async throws {
        let scripted = try team(tools: #"{"agentToAgent":{"enabled":true,"allow":["main","ti*"]}}"#)
        let status = try TeamworkStatus(json: try await scripted.gateway.team(["agentId": .string("default")]))
        #expect(status.enabled && status.reached == ["default", "tidy"] && status.agents.count == 3)
    }

    @Test func aPairingWithoutManageCannotReadOrChangeTeamwork() async throws {
        // Its view of the config leaves the setting out, so "on" would be a guess.
        let scripted = try team(tools: #"{"web":{"search":{}},"agentToAgent":{"enabled":false}}"#, scopes: Array(Self.admin.dropLast()))
        await #expect(throws: WorkspaceClientError.unavailable(.permissionRequired)) {
            try await scripted.gateway.team(["agentId": .string("default")])
        }
        await #expect(throws: WorkspaceClientError.unavailable(.permissionRequired)) {
            try await scripted.gateway.team(["agentId": .string("default"), "enabled": .boolean(true)])
        }
        #expect(scripted.methods.isEmpty)
    }

    // MARK: One bot asking another

    /// The `sessions_send` call a bot made, as its tool frames and the reread chat carried it.
    static let askedHelper = #"{"agentId":"helper","message":"Reply with exactly PEER_OK.","timeoutSeconds":30}"#
    static let helperAnsweredLive = #"{"content":[{"type":"text","text":"{\"runId\":\"d5651337-57a9-4831-ad1d-168cba89e3ec\",\"sessionKey\":\"agent:helper:main\",\"status\":\"ok\",\"delivery\":{\"status\":\"skipped\"},\"reply\":\"PEER_OK\"}"}],"details":{"runId":"d5651337-57a9-4831-ad1d-168cba89e3ec","sessionKey":"agent:helper:main","status":"ok","delivery":{"status":"skipped"},"reply":"PEER_OK"}}"#
    static let helperAnsweredSaved = #"{"runId":"d5651337-57a9-4831-ad1d-168cba89e3ec","sessionKey":"agent:helper:main","status":"ok","delivery":{"status":"skipped"},"reply":"PEER_OK"}"#
    /// The same call with Teamwork off.
    static let helperRefused = #"{"runId":"2f4e0249-df80-450b-bf4e-0f76fc64e393","status":"forbidden","error":"Agent-to-agent messaging is disabled. Set tools.agentToAgent.enabled=true to allow cross-agent sends.","sessionKey":"agent:helper:main"}"#

    static let sentWithoutWaiting = #"{"runId":"86e512d7-affd-4cef-84b4-3f76b570785e","status":"accepted","sessionKey":"agent:main:main","targetDisposition":"queued","delivery":{"status":"skipped"}}"#
    /// The two `agent` tool frames of that call, as the asking chat's devices got them.
    static let sendFrames = #"""
    [{"type":"event","event":"agent","payload":{"runId":"7b8fb39a-1456-4ad1-a1c6-980e2804a7e6","stream":"tool","data":{"phase":"start","name":"sessions_send","toolCallId":"call_fake_7","args":{"agentId":"helper","message":"Reply with exactly PEER_OK.","timeoutSeconds":30}},"sessionKey":"agent:main:bighelp:120dd2ca-ce83-437d-8768-44de7a073c8e","agentId":"main","seq":9,"ts":1798514796298,"session":{"key":"agent:main:bighelp:120dd2ca-ce83-437d-8768-44de7a073c8e","sessionModelRevision":"-erBNhWMACD7RAHo_8X3xzXsWIxN4GoegMSSud9kwIo","visibility":"shared","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"}},"createdAt":1798514795571,"kind":"direct","classification":"direct","agentId":"main","isMain":false,"isDock":false,"isBackground":false,"displayName":"team chat","hasMessages":true,"chatType":"direct","updatedAt":1798514795672,"archived":false,"sidebarRoot":false,"unread":true,"lastInteractionAt":1798514795650,"lastActivityAt":1798514795650,"sessionId":"d2c3f633-2aa1-4f22-ada4-403cec15bb45","lifecycleRevision":"fcd902c6-9a7d-4d6f-90db-b45b3eef8454","systemSent":true,"abortedLastRun":false,"effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"snapshotAt":1798514796300,"lastRunError":null,"suppressErrorNotice":false,"startedAt":1798514795650,"endedAt":null,"runtimeMs":null,"totalTokens":14428,"totalTokensFresh":true,"agentStatus":null,"controlOwnerSessionKey":null,"goal":null,"activeModelProvider":"fake","activeModel":"fake-model","placement":{"state":"local","generation":0,"createdAtMs":1798514795974,"updatedAtMs":1798514795974,"stateChangedAtMs":1798514795974},"activitySummary":{"state":"unavailable"},"hasBoard":false,"titlePending":false,"lastAssistantMessage":null,"participants":[],"participantCount":0,"archivedAt":null,"archivedBy":null,"archiveReason":null,"sidebarParentKey":null,"snoozedUntil":null,"snoozedAt":null,"markedUnreadAt":null,"observerDigest":null,"deviceFolder":null,"permissionMode":null,"communication":null,"label":null,"autoLabel":null,"icon":null,"color":null,"channelAvatarUrl":null,"category":null,"boardPresentation":null,"thinkingLevel":null,"cyberAccessProgram":null,"toolOverrides":null,"contextBudgetStatus":null,"promptCacheExpiresAt":null,"providerReview":null,"lastRunId":null,"hasAutomation":false,"backgroundProcessCount":null,"waitingForBackgroundProcess":null,"yieldWaitReasons":null},"updatedAt":1798514795672,"sessionId":"d2c3f633-2aa1-4f22-ada4-403cec15bb45","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"}},"participants":[],"participantCount":0,"kind":"direct","visibility":"shared","chatType":"direct","archived":false,"archivedAt":null,"archivedBy":null,"archiveReason":null,"sidebarRoot":false,"sidebarParentKey":null,"snoozedUntil":null,"snoozedAt":null,"unread":true,"markedUnreadAt":null,"agentStatus":null,"observerDigest":null,"activitySummary":{"state":"unavailable"},"lastActivityAt":1798514795650,"controlOwnerSessionKey":null,"deviceFolder":null,"permissionMode":null,"communication":null,"effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdAt":1798514795571,"label":null,"autoLabel":null,"icon":null,"color":null,"channelAvatarUrl":null,"category":null,"boardPresentation":null,"displayName":"team chat","titlePending":false,"lastAssistantMessage":null,"thinkingLevel":null,"cyberAccessProgram":null,"effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"toolOverrides":null,"systemSent":true,"abortedLastRun":false,"totalTokens":14428,"totalTokensFresh":true,"goal":null,"contextTokens":120000,"contextBudgetStatus":null,"promptCacheExpiresAt":null,"effectiveResponseUsage":"off","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","activeModelProvider":"fake","activeModel":"fake-model","modelOverrideSource":null,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"runtimeSelectionLocked":false,"lastRunError":null,"suppressErrorNotice":false,"providerReview":null,"lastRunId":null,"hasAutomation":false,"backgroundProcessCount":null,"waitingForBackgroundProcess":null,"yieldWaitReasons":null,"startedAt":1798514795650,"endedAt":null,"runtimeMs":null}},{"type":"event","event":"agent","payload":{"runId":"7b8fb39a-1456-4ad1-a1c6-980e2804a7e6","stream":"tool","data":{"phase":"result","name":"sessions_send","toolCallId":"call_fake_7","meta":"agent helper, timeout 30","isError":false,"commandBearing":false,"result":{"content":[{"type":"text","text":"{\"runId\":\"d5651337-57a9-4831-ad1d-168cba89e3ec\",\"sessionKey\":\"agent:helper:main\",\"status\":\"ok\",\"delivery\":{\"status\":\"skipped\"},\"reply\":\"PEER_OK\"}"}],"details":{"runId":"d5651337-57a9-4831-ad1d-168cba89e3ec","sessionKey":"agent:helper:main","status":"ok","delivery":{"status":"skipped"},"reply":"PEER_OK"}}},"sessionKey":"agent:main:bighelp:120dd2ca-ce83-437d-8768-44de7a073c8e","agentId":"main","seq":10,"ts":1798514797514,"session":{"key":"agent:main:bighelp:120dd2ca-ce83-437d-8768-44de7a073c8e","sessionModelRevision":"-erBNhWMACD7RAHo_8X3xzXsWIxN4GoegMSSud9kwIo","visibility":"shared","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"}},"createdAt":1798514795571,"kind":"direct","classification":"direct","agentId":"main","isMain":false,"isDock":false,"isBackground":false,"displayName":"team chat","hasMessages":true,"chatType":"direct","updatedAt":1798514795672,"archived":false,"sidebarRoot":false,"unread":true,"lastInteractionAt":1798514795650,"lastActivityAt":1798514795650,"sessionId":"d2c3f633-2aa1-4f22-ada4-403cec15bb45","lifecycleRevision":"fcd902c6-9a7d-4d6f-90db-b45b3eef8454","systemSent":true,"abortedLastRun":false,"effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"snapshotAt":1798514797515,"lastRunError":null,"suppressErrorNotice":false,"startedAt":1798514795650,"endedAt":null,"runtimeMs":null,"totalTokens":14428,"totalTokensFresh":true,"agentStatus":null,"controlOwnerSessionKey":null,"goal":null,"activeModelProvider":"fake","activeModel":"fake-model","placement":{"state":"local","generation":0,"createdAtMs":1798514795974,"updatedAtMs":1798514795974,"stateChangedAtMs":1798514795974},"activitySummary":{"state":"unavailable"},"hasBoard":false,"titlePending":false,"lastAssistantMessage":null,"participants":[],"participantCount":0,"archivedAt":null,"archivedBy":null,"archiveReason":null,"sidebarParentKey":null,"snoozedUntil":null,"snoozedAt":null,"markedUnreadAt":null,"observerDigest":null,"deviceFolder":null,"permissionMode":null,"communication":null,"label":null,"autoLabel":null,"icon":null,"color":null,"channelAvatarUrl":null,"category":null,"boardPresentation":null,"thinkingLevel":null,"cyberAccessProgram":null,"toolOverrides":null,"contextBudgetStatus":null,"promptCacheExpiresAt":null,"providerReview":null,"lastRunId":null,"hasAutomation":false,"backgroundProcessCount":null,"waitingForBackgroundProcess":null,"yieldWaitReasons":null},"updatedAt":1798514795672,"sessionId":"d2c3f633-2aa1-4f22-ada4-403cec15bb45","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798514198543"}},"participants":[],"participantCount":0,"kind":"direct","visibility":"shared","chatType":"direct","archived":false,"archivedAt":null,"archivedBy":null,"archiveReason":null,"sidebarRoot":false,"sidebarParentKey":null,"snoozedUntil":null,"snoozedAt":null,"unread":true,"markedUnreadAt":null,"agentStatus":null,"observerDigest":null,"activitySummary":{"state":"unavailable"},"lastActivityAt":1798514795650,"controlOwnerSessionKey":null,"deviceFolder":null,"permissionMode":null,"communication":null,"effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdAt":1798514795571,"label":null,"autoLabel":null,"icon":null,"color":null,"channelAvatarUrl":null,"category":null,"boardPresentation":null,"displayName":"team chat","titlePending":false,"lastAssistantMessage":null,"thinkingLevel":null,"cyberAccessProgram":null,"effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"toolOverrides":null,"systemSent":true,"abortedLastRun":false,"totalTokens":14428,"totalTokensFresh":true,"goal":null,"contextTokens":120000,"contextBudgetStatus":null,"promptCacheExpiresAt":null,"effectiveResponseUsage":"off","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","activeModelProvider":"fake","activeModel":"fake-model","modelOverrideSource":null,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"runtimeSelectionLocked":false,"lastRunError":null,"suppressErrorNotice":false,"providerReview":null,"lastRunId":null,"hasAutomation":false,"backgroundProcessCount":null,"waitingForBackgroundProcess":null,"yieldWaitReasons":null,"startedAt":1798514795650,"endedAt":null,"runtimeMs":null}}]
    """#

    @Test func theSendToolsLiveFramesCarryTheQuestionAndTheAnswer() throws {
        let scripted = try OpenClawScriptedGateway(methods: [])
        let frames = try #require(try OpenClawScriptedGateway.json(Self.sendFrames).array)
        let row = try #require(frames.first?.object?["payload"]?.object?["session"]?.object)
        try scripted.gateway.remember(row, profile: "default").attached = true
        let events = try frames.flatMap { try scripted.events($0) }
        let start = try #require(events.first { $0.type == "tool.start" })
        let done = try #require(events.first { $0.type == "tool.complete" })
        #expect(start.payload["tool_id"] == done.payload["tool_id"])
        // The chat keeps a tool's arguments and result as text (`DirectHermesProjection.jsonText`).
        let call = try #require(AgentTalkCall.parse(toolName: start.payload["name"]?.string,
                                                    arguments: DirectHermesProjection.jsonText(start.payload["args"])))
        #expect(call.targetID == "helper" && call.message == "Reply with exactly PEER_OK.")
        let reply = AgentTalkReply.parse(call, result: DirectHermesProjection.jsonText(done.payload["result"]), lifecycle: .succeeded)
        #expect(reply?.outcome == .answered && reply?.text == "PEER_OK")
    }

    @Test func aBotAskingAnotherBotReadsAsAgentTalk() throws {
        let call = try #require(AgentTalkCall.parse(toolName: "sessions_send", arguments: Self.askedHelper))
        #expect(call.targetID == "helper" && call.message == "Reply with exactly PEER_OK." && call.route == .chat)
        for answer in [Self.helperAnsweredLive, Self.helperAnsweredSaved] {
            let reply = try #require(AgentTalkReply.parse(call, result: answer, lifecycle: .succeeded))
            #expect(reply.outcome == .answered && reply.text == "PEER_OK")
        }
        #expect(AgentTalkReply.parse(call, result: Self.helperRefused, lifecycle: .succeeded)?.outcome == .failed)
        #expect(AgentTalkReply.parse(call, result: nil, lifecycle: .running) == nil)
        // Sent without waiting (`timeoutSeconds: 0`): there is no answer to show yet.
        #expect(AgentTalkReply.parse(call, result: Self.sentWithoutWaiting, lifecycle: .succeeded) == nil)
        // A send to one of the bot's own chats names no other bot.
        #expect(AgentTalkCall.parse(toolName: "sessions_send", arguments: #"{"label":"notes","message":"hello"}"#) == nil)
        // Hermes' own shapes read as before.
        let hermes = try #require(AgentTalkCall.parse(toolName: "terminal", arguments: #"{"command":"hermes -p finance chat -q 'What is due?'"}"#))
        #expect(hermes.targetID == "finance" && hermes.route == .chat)
        #expect(AgentTalkReply.parse(hermes, result: #"{"output":"Rent, on the first.","exit_code":0}"#, lifecycle: .succeeded)?.text == "Rent, on the first.")
        #expect(AgentTalkReply.parse(hermes, result: #"{"output":"","exit_code":1}"#, lifecycle: .succeeded)?.outcome == .failed)
    }

    /// OpenClaw's guide has a bot send to another bot's chat by its key. The same call as above, as the Gateway
    /// recorded it with `sessionKey` in place of `agentId`, live and in the chat read again.
    @Test func aBotAskingAnotherByItsChatsKeyReadsAsAgentTalk() async throws {
        let scripted = try OpenClawScriptedGateway(methods: [])
        let gateway = try #require(scripted.gateway)
        _ = try await gateway.workspace.roster()
        let frames = try #require(try OpenClawScriptedGateway.json(Self.sendFrames).array)
        let row = try #require(frames.first?.object?["payload"]?.object?["session"]?.object)
        let session = try gateway.remember(row, profile: "default")
        session.attached = true
        func asked(_ arguments: String, by asker: OpenClawSession) throws -> AgentTalkCall? {
            let given = try OpenClawScriptedGateway.json(arguments)
            return AgentTalkCall.parse(toolName: "sessions_send", arguments: DirectHermesProjection.jsonText(
                gateway.addressed(.string("sessions_send"), given, by: asker)))
        }
        let call = try #require(try asked(#"{"sessionKey":"agent:helper:main","message":"Reply with exactly PEER_OK."}"#, by: session))
        #expect(call.targetID == "helper" && call.message == "Reply with exactly PEER_OK." && call.route == .chat)
        // The live frames carry it to the chat.
        var frame = try #require(frames.first?.object)
        var payload = try #require(frame["payload"]?.object), data = try #require(payload["data"]?.object)
        data["args"] = .object(["sessionKey": .string("agent:helper:main"), "message": .string("Ready?")])
        payload["data"] = .object(data)
        frame["payload"] = .object(payload)
        let start = try #require(try scripted.events(.object(frame)).first { $0.type == "tool.start" })
        #expect(start.payload["args"]?.object?["agentId"] == .string("helper"))
        // The bot's own chats, by key or by the name they have for the bot itself, are nobody else.
        for own in ["agent:main:main", "agent:MAIN:bighelp:7eda8d26-836c-4a13-a466-9be12aca9eb2", "main"] {
            #expect(try asked(#"{"message":"hello","sessionKey":"\#(own)"}"#, by: session) == nil)
        }
        // Another bot asking the Gateway's default one: the app knows that bot as "default".
        let helper = OpenClawSession(id: "helper-chat", profile: "helper", key: "agent:helper:main", row: [:])
        #expect(try asked(#"{"message":"hello","sessionKey":"agent:main:main"}"#, by: helper)?.targetID == "default")
        #expect(try asked(#"{"message":"hello","sessionKey":"agent:helper:notes"}"#, by: helper) == nil)
        // Every other tool keeps its arguments.
        let given = JSON.object(["sessionKey": .string("agent:helper:main")])
        #expect(gateway.addressed(.string("sessions_history"), given, by: session) == given)
    }

    // MARK: What needs the optional plugin

    /// Hermes' words for these name an update in Settings or a newer Hermes, which OpenClaw has neither of.
    @Test func whatNeedsTheOptionalPluginSaysSoOnOpenClaw() throws {
        let owner = try OpenClawAdaptedHost(OpenClawScriptedGateway(methods: [])).owner
        #expect(owner.isOpenClaw)
        for feature in OpenClawPlugin.Feature.allCases {
            let words = OpenClawPlugin.explanation(for: feature)
            #expect(words.contains("optional Bighelp plugin for OpenClaw") && !words.contains("Hermes") && !words.contains("Update"))
        }
        #expect(BigFileUploadFailure.pluginRequired.on(openClaw: true).message == OpenClawPlugin.explanation(for: .bigFiles))
        #expect(BigFileUploadFailure.pluginRequired.on(openClaw: false).message == BigFileUploads.updatePluginMessage)
        #expect(BigFileUploadFailure.connection.on(openClaw: true) == .connection)
        let store = PhotoActionsSettingsStore()
        #expect(store.pluginNote == "Update the Bighelp plugin on this computer to use Photo actions.")
        store.isOpenClaw = { true }
        #expect(store.pluginNote == OpenClawPlugin.explanation(for: .photoActions))
        #expect(LiveVoiceUnavailable.openClawMessage("openclaw_needs_plugin") == OpenClawPlugin.explanation(for: .geminiLive))
    }

    /// A Gemini call is the plugin's own. With none on the computer the refusal says which plugin, for the
    /// readiness check and the call alike.
    @Test func aGeminiCallWithoutThePluginNamesIt() async throws {
        let host = try OpenClawAdaptedHost(OpenClawScriptedGateway(methods: []))
        let owner = host.owner
        let client = DirectHermesWorkspaceClient(rpc: host, http: host, owner: owner, capabilities: .disconnected,
                                                 currentOwner: { owner })
        for operation in [WorkspaceOperation.nativeVoiceGeminiStatus, .nativeVoiceGeminiOffer] {
            await #expect(throws: WorkspaceClientError.rejected(code: "voice_provider_openclaw_needs_plugin")) {
                try await client.perform(operation, payload: [:], owner: owner)
            }
        }
    }

    // MARK: The computer's page

    /// `update.status` for an admin pairing on a Gateway that found nothing newer.
    static let upToDate = #"{"sentinel":null,"updateAvailable":null,"effectiveChannel":"stable","schedule":{"channel":"stable","autoEnabled":false,"install":{"kind":"package"}}}"#
    /// The same with a newer version. This Gateway never had one, so the `updateAvailable` part is
    /// written from its schema (`currentVersion`, `latestVersion`, `channel`), not recorded.
    static let updateFound = #"{"sentinel":null,"updateAvailable":{"currentVersion":"2026.12.22","latestVersion":"2027.1.4","channel":"stable"},"effectiveChannel":"stable"}"#
    static let restartScheduled = #"{"ok":true,"status":"scheduled","preflight":{"safe":true,"counts":{"queueSize":0,"pendingReplies":0,"embeddedRuns":0,"backgroundExecSessions":0,"agentRuns":0,"acpRuns":0,"mediaRuns":0,"sessionAdmissions":0,"chatRuns":0,"queuedTurns":0,"terminalSessions":0,"rootRequests":0,"cronRuns":0,"sessionMutations":0,"terminalPersistence":0,"lifecycleWrites":0,"totalActive":0},"blockers":[],"summary":"safe to restart now"},"restart":{"ok":true,"pid":24570,"signal":"SIGUSR2","reason":"bighelp","mode":"emit","cooldownMsApplied":0,"delayMs":0,"coalesced":false,"emitHooksQueued":false}}"#
    /// What every device heard next.
    static let restarting = #"{"type":"event","event":"shutdown","payload":{"reason":"gateway restarting","restartExpectedMs":1500}}"#

    /// `status` is cut to its version, the one field the page reads.
    private func computer(scopes: [String] = admin, update: String = upToDate) throws -> (OpenClawScriptedGateway, OpenClawAdministration) {
        let scripted = try OpenClawScriptedGateway(methods: ["status", "update.status", "gateway.restart.request"], scopes: scopes)
        scripted.answer = { [unowned scripted] method, params in
            switch method {
            case "status": return .object(["runtimeVersion": .string("2026.12.22")])
            case "update.status":
                if !scopes.contains("operator.admin") { throw try scripted.refusal(Self.needsAdmin) }
                return try OpenClawScriptedGateway.json(update)
            case "gateway.restart.request":
                if !scopes.contains("operator.admin") { throw try scripted.refusal(Self.needsAdmin) }
                #expect(params["target"] == nil && params["reason"]?.string?.isEmpty == false)
                return try OpenClawScriptedGateway.json(Self.restartScheduled)
            default: throw DirectHermesError.invalidResponse
            }
        }
        return (scripted, OpenClawAdministration(gateway: scripted.gateway, profile: "default") { true })
    }

    @Test func theComputersPageShowsTheGatewaysVersionAndOffersRestartToAManagePairing() async throws {
        let (scripted, service) = try computer()
        #expect(try await service.gatewayFacts() == .init(version: "2026.12.22", updateAvailable: nil, canRestart: true))
        try await service.restartGateway()
        #expect(scripted.methods == ["status", "update.status", "gateway.restart.request"])
        // The Gateway then tells every device it is going, and the app's connection is made again.
        #expect(throws: DirectHermesError.disconnected(outcomeUnknown: true)) { try scripted.events(Self.restarting) }
        let (other, newer) = try computer(update: Self.updateFound)
        #expect(try await newer.gatewayFacts().updateAvailable == "2027.1.4")
        #expect(other.methods == ["status", "update.status"])
    }

    @Test func aPairingWithoutManageSeesTheVersionAndNoRestart() async throws {
        let (scripted, service) = try computer(scopes: Array(Self.admin.dropLast()))
        #expect(try await service.gatewayFacts() == .init(version: "2026.12.22", updateAvailable: nil, canRestart: false))
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) { try await service.restartGateway() }
        #expect(scripted.methods == ["status"])
    }
}

extension OpenClawComputerOperationsTests {
    private func reactionClient(_ scripted: OpenClawScriptedGateway) throws -> DirectHermesConversationClient {
        let host = try OpenClawAdaptedHost(scripted)
        let id = Self.reactionChatID
        let coordinate = try WorkspaceSessionCoordinate(owner: host.owner, profileID: "helper", sessionID: id,
            storedSessionID: id, runtimeSessionID: id)
        let lease = try DirectHermesOwnedRPC(base: host, owner: host.owner, currentOwner: { host.owner })
        return try DirectHermesConversationClient(rpc: lease, hostIdentity: host.owner.cacheScopeID,
            profile: "helper", runtimeID: id, storedID: id, title: "Reaction test", epoch: scripted.gateway.connectID,
            drafts: .init(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
            workspaceSession: coordinate)
    }

    @Test(arguments: [200, 2_000])
    func reactionReadsAfterAReply(count: Int) async throws {
        let (scripted, chat, _) = try reactions()
        let client = try reactionClient(scripted)
        let key = chat.key, id = chat.id
        var messages: [JSON] = []
        for n in 1...count {
            let role = n.isMultiple(of: 2) ? "assistant" : "user"
            let entry = "entry-\(n)"
            chat.recordEntry(n, entry, role)
            messages.append(.object(["role": .string(role), "content": .string("Sample"),
                "__openclaw": .object(["seq": .integer(n), "id": .string(entry)])]))
        }
        scripted.answer = { method, params in
            switch method {
            case "chat.history":
                let end = params["cursor"]?.string.flatMap(Int.init) ?? count
                let start = max(0, end - 200)
                var page: Object = ["sessionKey": .string(key), "sessionId": .string(id),
                    "messages": .array(Array(messages[start..<end])), "hasMore": .boolean(start > 0)]
                if start > 0 { page["olderCursor"] = .string(String(start)) }
                return .object(page)
            case "session.reactions.list":
                return .object(["sessionId": .string(id), "reactions": .object([
                    "entry-1": .array([.object(["emoji": .string("👍")])])])])
            case "sessions.list":
                return .object(["sessions": .array([])])
            default: throw DirectHermesError.invalidResponse
            }
        }
        let events = try scripted.events(.object(["type": .string("event"), "event": .string("chat"),
            "payload": .object(["sessionId": .string(id), "sessionKey": .string(key), "runId": .string("reply"),
                "state": .string("final"), "message": .object(["role": .string("assistant"), "content": .string("Done")])])]))
        for event in events {
            if event.type == "sessions.changed" {
                _ = try await scripted.gateway.catalog(.init(path: "/api/sessions", method: .get,
                    query: [.init(name: "profile", value: "helper")]))
            } else { client.receive(event) }
        }
        await client.reactionHydrationTask?.value
        print("TRACE", count, events.map(\.type), Dictionary(grouping: scripted.calls, by: \.method).mapValues(\.count))
        #expect(client.retainedMessageReactions[1]?.reactions.first?.emoji == "👍")
        #expect(scripted.calls.map(\.method) == ["session.reactions.list"])
    }
}

extension OpenClawAdaptedHost: OpenClawReactionReading {
    func openClawReactions(sessionID: String, profile: String, previous: [Int: String]) async throws
        -> DirectHermesDurableReactionSnapshot? {
        try await scripted.gateway.reactionSnapshot(sessionID: sessionID, profile: profile, previous: previous)
    }
}

extension OpenClawComputerOperationsTests {
    @Test func reactionReadbackKeepsLiveUpdatesAndOnlyAnOwnedEmptyMapRemovesThem() async throws {
        let (scripted, chat, _) = try reactions()
        let client = try reactionClient(scripted)
        chat.recordEntry(4, Self.secondAnswer, "assistant")
        let id = chat.id
        let empty: JSON = .object(["sessionId": .string(id), "reactions": .object([:])])
        let frame = try #require(try scripted.events(Self.reactionFrame).first)
        client.receive(frame)
        #expect(client.messageReactions[4]?.reactions.first?.emoji == "👍")
        func refresh() async {
            client.scheduleDurableMessageReactionHydration(activation: [:])
            await client.reactionHydrationTask?.value
        }
        for reply: JSON in [.null, .object(["sessionId": .string("other"), "reactions": .object([:])]),
                            .object(["sessionId": .string(id), "hasMore": .boolean(true), "reactions": .object([:])]),
                            .object(["sessionId": .string(id), "sessionKey": .string("other"), "reactions": .object([:])]),
                            .object(["sessionId": .string(id), "reactions": .object([Self.secondAnswer: .array([.null])])])] {
            scripted.answer = { _, _ in reply }
            await refresh()
            #expect(client.messageReactions[4]?.reactions.first?.emoji == "👍")
        }
        scripted.answer = { _, _ in throw DirectHermesError.invalidResponse }
        await refresh()
        #expect(client.messageReactions[4]?.reactions.first?.emoji == "👍")
        scripted.answer = { _, _ in empty }
        await refresh()
        #expect(client.messageReactions[4]?.reactions.isEmpty == true)
        // A newer frame while the read is outstanding takes precedence over an older empty reply.
        scripted.answer = { [weak client] _, _ in
            client?.receiveObserved(type: "message.reaction", payload: frame.payload)
            return empty
        }
        await refresh()
        #expect(client.messageReactions[4]?.reactions.first?.emoji == "👍")
        scripted.answer = { _, _ in empty }
        client.scheduleDurableMessageReactionHydration(activation: [:])
        client.reactionHydrationTask?.cancel()
        await client.reactionHydrationTask?.value
        #expect(client.messageReactions[4]?.reactions.first?.emoji == "👍")
        scripted.answer = { [unowned scripted] _, _ in
            _ = try scripted.gateway.remember(["key": .string(Self.reactionChatKey), "sessionId": .string("new")],
                                              profile: "helper")
            return empty
        }
        await refresh()
        #expect(client.messageReactions[4]?.reactions.first?.emoji == "👍")
    }

    @Test func aReconnectedChatFindsANewlyReactedEntryInOneWindow() async throws {
        let (scripted, _, _) = try reactions()
        let client = try reactionClient(scripted)
        let (next, _, _) = try reactions()
        let host = try OpenClawAdaptedHost(next)
        client.suspend()
        client.rebind(try DirectHermesOwnedRPC(base: host, owner: host.owner, currentOwner: { host.owner }))
        let original = next.answer
        next.answer = { method, params in
            if method == "session.reactions.list" {
                return .object(["sessionId": .string(Self.reactionChatID), "reactions": .object([
                    Self.secondAnswer: .array([.object(["emoji": .string("👍")])])])])
            }
            return try original(method, params)
        }
        client.scheduleDurableMessageReactionHydration(activation: [:])
        await client.reactionHydrationTask?.value
        #expect(next.methods == ["session.reactions.list", "chat.history"])
        #expect(client.messageReactions[4]?.reactions.first?.emoji == "👍")
        client.scheduleDurableMessageReactionHydration(activation: [:])
        await client.reactionHydrationTask?.value
        #expect(next.methods == ["session.reactions.list", "chat.history", "session.reactions.list"])
    }
}

extension OpenClawComputerOperationsTests {
    @Test func remoteRemovalOverridesTheSavedReactionShownByTheChat() async throws {
        let (scripted, chat, _) = try reactions()
        let client = try reactionClient(scripted)
        let row = TimelineItem(id: "\(chat.id):row:4", role: .assistant,
            sender: .agent(id: "helper", snapshot: .init(name: "Helper")), content: .message("Saved"),
            metadata: .init(source: "OpenClaw", delivery: "Saved", sourceOrder: 4,
                            reactions: [.init(emoji: "👍", author: .user, occurredAt: nil, isSeen: nil)]))
        try client.seedWorkspaceHistory(.init(id: chat.id, kind: .direct, agentIDs: ["helper"],
                                            title: "Reaction test", remoteStoredID: chat.id, items: [row]))
        let model = ChatModel(conversationID: chat.id, client: client, initialItems: [row])
        client.model = model
        #expect(model.nativeMessageReactionPresentation(for: row).reactions.first?.emoji == "👍")
        client.scheduleDurableMessageReactionHydration(activation: [:])
        await client.reactionHydrationTask?.value
        #expect(model.nativeMessageReactionPresentation(for: row).reactions.isEmpty)
        #expect(scripted.methods == ["session.reactions.list"])
    }

    @Test func aRetiredLeaseAndAnUnsupportedGatewayNeverPageOrClearTheChat() async throws {
        for supported in [true, false] {
            let (scripted, chat, _) = try reactions(methods: supported ? ["session.reactions.list"] : [])
            let client = try reactionClient(scripted)
            chat.recordEntry(4, Self.secondAnswer, "assistant")
            let frame = try #require(try scripted.events(Self.reactionFrame).first)
            client.receive(frame)
            let host = try OpenClawAdaptedHost(scripted)
            var owner: WorkspaceOwner? = host.owner
            client.suspend()
            client.rebind(try DirectHermesOwnedRPC(base: host, owner: host.owner, currentOwner: { owner }))
            scripted.answer = { _, _ in
                owner = nil
                return .object(["sessionId": .string(Self.reactionChatID), "reactions": .object([:])])
            }
            client.scheduleDurableMessageReactionHydration(activation: [:])
            await client.reactionHydrationTask?.value
            #expect(client.messageReactions[4]?.reactions.first?.emoji == "👍")
            #expect(scripted.methods == (supported ? ["session.reactions.list"] : []))
        }
    }
}
