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

    @Test func aPairingWithoutManageIsToldWhyAFileWasNotSaved() async throws {
        let (_, client, owner) = try await files(scopes: Array(Self.admin.dropLast()))
        let refused = await #expect(throws: DirectHermesError.self) {
            try await client.writeTextFile(path: "/home/sample/orchard/README.md", text: "x", profileID: "helper", owner: owner)
        }
        guard case .rpcRejected(4030, let message) = refused else { Issue.record("not a refusal"); return }
        #expect(message.sentence == "OpenClaw said: Saving a file needs this computer added with Manage this Gateway on")
    }
}
