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
}
