import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawMCPTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    @Test func regularPairingUsesFilteredConfigAndOnlyReadsSharedGrantState() async throws {
        var calls = [String]()
        var failure = false
        let gateway = OpenClawGateway(scope: "standard") { method, params in
            calls.append(method)
            #expect(params.isEmpty)
            switch method {
            case "config.get":
                // A normal pairing gets Booleans for private filter/mTLS fields.
                return .object(["config": .object(["mcp": .object(["servers": .object([
                    "work tools": .object(["url": .string("https://example.invalid"), "auth": .string("oauth"),
                                          "toolFilter": .boolean(true), "clientKey": .boolean(false)]),
                    "local": .object(["command": .string("private"), "enabled": .boolean(false)]),
                ])])])])
            case "mcp.authStatus":
                if failure { throw WorkspaceClientError.invalidResponse }
                return .object(["servers": .array([
                    .object(["serverName": .string("other"), "state": .string("authorized")]),
                    .object(["serverName": .string("work tools"), "state": .string("unauthenticated")])
                ])])
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let methods = ["agents.list", "sessions.list", "chat.history", "config.get", "config.patch", "mcp.authStatus"]
        let scopes = ["operator.read", "operator.write", "operator.approvals", "operator.questions"]
        _ = try gateway.receive(.object([
            "type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": .array(scopes.map(JSON.string))]),
                "features": .object(["methods": .array(methods.map(JSON.string))])])]))
        let service = OpenClawAdministration(gateway: gateway, profile: "default") { true }
        let result = try await service.mcpInventory()
        #expect(result.access == .readOnly)
        #expect(result.servers.map(\.name) == ["local", "work tools"])
        #expect(result.servers.map(\.transport) == [.local, .sse])
        #expect(result.servers.last?.signIn == .unauthenticated)
        #expect(result.servers.last?.filter == true)
        #expect(result.servers.first?.enabled == false)
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            try await service.changeMCP(.remove("local"), from: result)
        }
        #expect(calls == ["config.get", "mcp.authStatus"])
        failure = true
        let repeated = try await service.mcpInventory()
        #expect(repeated.servers.count == 2)
        #expect(repeated.servers.last?.signIn == .unavailable)
    }

    @Test func adminToggleChangesOneBooleanAndPreservesHiddenSettings() async throws {
        let fixture = OpenClawAdministrationTests.Fixture()
        fixture.host["mcp"] = .object(["servers": .object([
            "issues": .object(["transport": .string("streamable-http"), "url": .string("https://example.invalid/private"),
                "headers": .object(["Authorization": .string("private")]), "toolFilter": .object(["include": .array([.string("*")])]),
                "requestTimeoutMs": .integer(2_000)])
        ])])
        let service = try fixture.client()
        let snapshot = try await service.mcpInventory()
        #expect(snapshot.access == .edit)
        #expect(snapshot.servers.first?.transport == .stream)
        #expect(snapshot.servers.first?.requestTimeout == 2_000)
        #expect(snapshot.servers.first?.filter == true)
        #expect(!String(reflecting: snapshot).contains("private"))
        let updated = try await service.changeMCP(.enable("issues", false), from: snapshot)
        #expect(updated.servers.first?.enabled == false)
        let patch = try #require(fixture.calls.first { $0.0 == "config.patch" }?.1)
        #expect(patch["baseHash"] == .string("v1"))
        let raw = try #require(patch["raw"]?.string)
        let delta = try JSONDecoder().decode(JSON.self, from: Data(raw.utf8))
        #expect(delta == .object(["mcp": .object(["servers": .object(["issues": .object(["enabled": .boolean(false)])])])]))
        await #expect(throws: WorkspaceClientError.conflict) { try await service.changeMCP(.remove("issues"), from: snapshot) }
        fixture.current = false
        await #expect(throws: WorkspaceClientError.ownerChanged) { try await service.changeMCP(.remove("issues"), from: updated) }
        #expect(fixture.calls.filter { $0.0 == "config.patch" }.count == 1)
    }

    @Test func emptyAndUnappliedConfigsAreDistinctAndUnsafeDraftsAreRejected() async throws {
        let fixture = OpenClawAdministrationTests.Fixture()
        let service = try fixture.client()
        let empty = try await service.mcpInventory()
        #expect(empty.servers.isEmpty && empty.access == .edit)
        var draft = OpenClawMCP.Draft()
        draft.name = "one"
        draft.url = "https://example.invalid/?key=private"
        #expect(throws: WorkspaceClientError.invalidRequest) { try draft.fields() }
        draft.url = "https://example.invalid/mcp"
        let result = try await service.changeMCP(.add(draft), from: empty)
        #expect(result.servers.first?.enabled == false)
        await #expect(throws: WorkspaceClientError.conflict) { try await service.changeMCP(.add(draft), from: result) }
        fixture.partial = true
        let pending = try await service.mcpInventory()
        #expect(pending.access == .pending)
        #expect(pending.servers.count == 1)
        fixture.partial = false
        fixture.hash = "v3"
        let current = try await service.mcpInventory()
        let removed = try await service.changeMCP(.remove("one"), from: current)
        #expect(removed.servers.isEmpty)
    }
}
