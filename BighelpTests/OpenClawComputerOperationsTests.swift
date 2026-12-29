import Foundation
import Testing
@testable import Bighelp

/// The app's own Hermes clients, pointed at the adapter the way `DirectHermesClient` points them:
/// socket calls go to `rpc`, HTTP routes to `http`. A plain HTTP read of a Hermes route goes to the
/// Gateway's own web server, which answered 404 "Not Found" for every one tried.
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
     {"id":"tidy","name":"tidy","identity":{"name":"tidy"},"workspace":"/home/sample/workspace/tidy","workspaceGit":true,"agentRuntime":{"id":"auto","cloudPlacementSupported":false,"devicePlacementSupported":false,"source":"implicit"},"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","model":{"primary":"fake/fake-model"},"defaultPermissionMode":"full","createdVia":"operator","creatorAgentId":null,"createdAt":1798514414660}]
    """#
    static let skillNames = #"{"skills":[{"name":"canvas"},{"name":"github"},{"name":"healthcheck"}]}"#
    static let deleted = #"""
    {"ok":true,"agentId":"tidy","removedBindings":0,"removed":[{"path":"/home/sample/state/agents/tidy/agent/openclaw-agent.sqlite","method":"trash"},{"path":"/home/sample/state/agents/tidy/agent","method":"trash"},{"path":"/home/sample/state/agents/tidy/sessions","method":"trash"}],"failed":[]}
    """#
    /// The Gateway's answer to a pairing without Manage this Gateway.
    static let needsAdmin = #"{"code":"FORBIDDEN","message":"missing scope: operator.admin","details":{"code":"MISSING_SCOPE","missingScope":"operator.admin","requiredScopes":["operator.admin"]}}"#
    static let legacyOwner = #"{"code":"INVALID_REQUEST","message":"Agent \"spare\" owns the legacy shared auth store and cannot be deleted. Run openclaw doctor --fix to migrate shared auth, then retry."}"#

    /// A Gateway with three bots that removes one the way the real one did.
    private func bots(scopes: [String] = admin) throws -> (OpenClawScriptedGateway, DirectHermesProfileLifecycleClient) {
        let scripted = try OpenClawScriptedGateway(methods: ["agents.delete", "skills.status"], scopes: scopes)
        scripted.agents = try #require(try OpenClawScriptedGateway.json(Self.roster).array)
        scripted.answer = { [unowned scripted] method, params in
            switch method {
            case "skills.status": return try OpenClawScriptedGateway.json(Self.skillNames)
            case "agents.delete":
                if !scopes.contains("operator.admin") { throw try scripted.refusal(Self.needsAdmin) }
                if params["agentId"] == .string("spare") { throw try scripted.refusal(Self.legacyOwner) }
                #expect(params == ["agentId": .string("tidy")])
                scripted.agents.removeAll { $0.object?["id"] == .string("tidy") }
                return try OpenClawScriptedGateway.json(Self.deleted)
            default: throw DirectHermesError.invalidResponse
            }
        }
        let host = try OpenClawAdaptedHost(scripted)
        let owner = host.owner
        return (scripted, DirectHermesProfileLifecycleClient(rpc: host, http: host, owner: owner, currentOwner: { owner }))
    }

    @Test func deleteBotRemovesItFromTheGateway() async throws {
        let (scripted, client) = try bots()
        #expect(scripted.gateway.workspace.canDeleteAgents)
        let review = try await client.prepareDelete(profileID: "tidy")
        let result = try await client.delete(reviewed: review) { change in
            #expect(change == .deleted(profileID: "tidy"))
        }
        #expect(result.catalog.profiles.map(\.id) == ["default", "spare"])
        #expect(scripted.calls.filter { $0.method == "agents.delete" }.count == 1)
    }

    @Test func aPairingWithoutManageNeverAsksTheGatewayToDeleteABot() async throws {
        let (scripted, client) = try bots(scopes: Array(Self.admin.dropLast()))
        #expect(!scripted.gateway.workspace.canDeleteAgents)
        let review = try await client.prepareDelete(profileID: "tidy")
        await #expect(throws: HermesProfileLifecycleError.outcomeUnknown) {
            try await client.delete(reviewed: review) { _ in }
        }
        #expect(!scripted.methods.contains("agents.delete"))
        // The adapter's own words, for a caller that shows them.
        let refused = await #expect(throws: DirectHermesError.self) {
            try await scripted.gateway.http(.init(path: "/api/profiles/tidy", method: .delete))
        }
        guard case .rpcRejected(4030, let message) = refused else { Issue.record("not a refusal"); return }
        #expect(message.sentence == "OpenClaw said: Deleting a bot needs this computer added with Manage this Gateway on")
    }

    @Test func aBotTheGatewayKeepsIsStillThereAfterDelete() async throws {
        let (scripted, client) = try bots()
        let review = try await client.prepareDelete(profileID: "spare")
        await #expect(throws: HermesProfileLifecycleError.outcomeUnknown) {
            try await client.delete(reviewed: review) { _ in }
        }
        #expect(scripted.agents.count == 3)
        // The default bot is never asked about: Hermes' client and the adapter both refuse first.
        await #expect(throws: HermesProfileLifecycleError.currentProfileProtected) {
            try await client.prepareDelete(profileID: "default")
        }
        await #expect(throws: WorkspaceClientError.unavailable(.policyRestricted)) {
            try await scripted.gateway.http(.init(path: "/api/profiles/default", method: .delete))
        }
        #expect(scripted.calls.filter { $0.method == "agents.delete" }.count == 1)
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
    static let changed = #"{"code":"INVALID_REQUEST","message":"Session agent:clerk:bighelp:30c77ecd-f9e9-4228-819a-32ebc71644bd changed before deletion. Retry.","details":{"reason":"session-changed"}}"#

    /// The bot's chats as the Gateway kept them. `sessions.describe` answered the list's row without
    /// its last message and with `activitySummary`; a delete took the row away. Times are moved to
    /// end today, the pear order 100 days ago and the archived apple order 200 days ago.
    private func chats(scopes: [String] = admin) throws -> (OpenClawScriptedGateway, DirectHermesSessionMaintenanceClient) {
        let scripted = try OpenClawScriptedGateway(methods: ["sessions.describe", "sessions.delete"], scopes: scopes)
        scripted.agents = [.object(["id": .string("main")]), .object(["id": .string("clerk")])]
        let recorded = try #require(try OpenClawScriptedGateway.json(Self.clerkChats).array).compactMap(\.object)
        let shift = Date().timeIntervalSince1970 * 1000 - 1_798_515_234_777
        var rows = recorded.map { row -> Object in
            var row = row
            let age: Double = row["sessionId"] == .string(Self.pearOrder) ? 100 : row["sessionId"] == .string(Self.appleOrder) ? 200 : 0
            for field in ["createdAt", "updatedAt", "lastActivityAt", "lastInteractionAt", "startedAt"] {
                if let time = row[field]?.number { row[field] = .number((time + shift - age * 86_400_000).rounded()) }
            }
            return row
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
                if !scopes.contains("operator.admin") { throw try scripted.refusal(Self.needsAdmin) }
                guard let index = rows.firstIndex(where: { $0["key"] == params["key"] && $0["sessionId"] == params["expectedSessionId"] })
                else { throw try scripted.refusal(Self.changed) }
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
        #expect(listed.filter(\.hidden).map(\.id) == [Self.botChat])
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

    @Test func aPairingWithoutManageDeletesNoChatAndIsToldWhy() async throws {
        let (scripted, client) = try chats(scopes: Array(Self.admin.dropLast()))
        let review = try await client.prepareEmptyDelete(profileID: "clerk")
        await #expect(throws: HermesSessionMaintenanceError.outcomeUnknown) { try await client.deleteEmpty(reviewed: review) }
        #expect(try await client.statistics(profileID: "clerk").total == 5)
        let refused = await #expect(throws: DirectHermesError.self) {
            try await scripted.gateway.rpc("session.delete", ["session_id": .string(Self.pearOrder), "profile": .string("clerk")])
        }
        guard case .rpcRejected(4030, let message) = refused else { Issue.record("not a refusal"); return }
        #expect(message.sentence == "OpenClaw said: Deleting a chat needs this computer added with Manage this Gateway on")
    }
}
