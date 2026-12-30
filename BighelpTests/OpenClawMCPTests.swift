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

    @MainActor
    private final class OAuthFixture {
        var calls: [(String, Object)] = []
        var hash = "one"
        var current = true
        var enabled = true
        var personal = false
        var profile = false
        var authorized = false
        var authorizeOnComplete = true
        var resultStatus = "redirect"
        var redirect = "http://127.0.0.1:18789/oauth/mcp/callback"
        var publicOrigin = false
        var authorizedURLOverride: String?
        var callback = "http://127.0.0.1:18789/oauth/mcp/callback?code=fixture-code&state=fixture-state"

        func response() -> Object {
            var url = URLComponents(string: "https://accounts.example.invalid/authorize")!
            url.queryItems = [
                .init(name: "response_type", value: "code"),
                .init(name: "state", value: "fixture-state"),
                .init(name: "redirect_uri", value: redirect)
            ]
            return ["status": .string(resultStatus), "serverName": .string("docs"),
                    "authorizationUrl": .string(authorizedURLOverride ?? url.url!.absoluteString),
                    "redirectUrl": .string(redirect), "usesPublicOrigin": .boolean(publicOrigin)]
        }

        func service(admin: Bool = true, secure: Bool = true, supported: Bool = true) throws -> OpenClawAdministration {
            let gateway = OpenClawGateway(scope: "oauth-fixture") { [self] method, input in
                calls.append((method, input))
                switch method {
                case "config.get":
                    var oauth: Object = [:]
                    if personal { oauth["identity"] = .string("per-requester") }
                    if profile { oauth["authProfileId"] = .string("existing") }
                    let config: JSON = .object(["mcp": .object(["servers": .object([
                        "docs": .object(["enabled": .boolean(enabled), "url": .string("https://mcp.example.invalid/mcp"),
                                         "transport": .string("streamable-http"), "auth": .string("oauth"),
                                         "oauth": .object(oauth)])
                    ])])])
                    return .object(["valid": .boolean(true), "hash": .string(hash), "sourceConfig": config,
                                    "config": config])
                case "mcp.authStatus":
                    return .object(["servers": .array([.object(["serverName": .string("docs"),
                        "state": .string(authorized ? "authorized" : "unauthenticated")])])])
                case "mcp.authLogin":
                    #expect(input["serverName"] == .string("docs"))
                    if let submitted = input["callbackUrl"] {
                        #expect(submitted == .string(callback))
                        if authorizeOnComplete { authorized = true }
                        return .object(["status": .string("authorized"), "serverName": .string("docs")])
                    }
                    #expect(input.count == 1) // Native link, not a browser-origin wizard.
                    return .object(response())
                default: throw WorkspaceClientError.invalidRequest
                }
            }
            var methods = ["agents.list", "sessions.list", "chat.history", "config.get", "config.patch", "mcp.authStatus"]
            if supported { methods.append("mcp.authLogin") }
            _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
                "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                    "auth": .object(["role": .string("operator"), "scopes": .array([.string(admin ? "operator.admin" : "operator.read")])]),
                    "features": .object(["methods": .array(methods.map(JSON.string))])])]))
            return OpenClawAdministration(gateway: gateway, profile: "default", secureTransport: secure) { self.current }
        }

        var logins: [Object] { calls.filter { $0.0 == "mcp.authLogin" }.map { $0.1 } }
    }

    @Test func sharedOAuthUsesNativeGatewayLinkAndVerifiesSavedGrant() async throws {
        let fixture = OAuthFixture()
        let service = try fixture.service()
        let snapshot = try await service.mcpInventory()
        #expect(service.supportsMCPOAuth)
        #expect(snapshot.servers.first?.signIn == .unauthenticated)
        guard case .redirect(let flow) = try await service.startMCPOAuth(name: "docs", from: snapshot) else {
            Issue.record("Expected the Gateway's browser link")
            return
        }
        #expect(flow.authorizationURL.host == "accounts.example.invalid")
        #expect(!flow.usesPublicOrigin)
        #expect(fixture.logins == [["serverName": .string("docs")]])
        #expect(try await service.pollMCPOAuth(flow).servers.first?.signIn == .unauthenticated)
        for unsafe in [
            fixture.callback.replacingOccurrences(of: "fixture-state", with: "wrong"),
            fixture.callback.replacingOccurrences(of: "127.0.0.1", with: "example.invalid"),
            fixture.callback.replacingOccurrences(of: "18789", with: "18790"),
            fixture.callback.replacingOccurrences(of: "/oauth/mcp/callback", with: "/different"),
            fixture.callback + "&state=fixture-state", fixture.callback + "&code=extra", fixture.callback + "#fragment"
        ] {
            await #expect(throws: WorkspaceClientError.invalidRequest) {
                try await service.completeMCPOAuth(flow, callback: unsafe)
            }
        }
        #expect(fixture.logins.count == 1)
        let done = try await service.completeMCPOAuth(flow, callback: fixture.callback)
        #expect(done.servers.first?.signIn == .authorized)
        #expect(fixture.logins.count == 2)
        // A callback already consumed by the Gateway must not be replayed.
        _ = try await service.completeMCPOAuth(flow, callback: fixture.callback)
        #expect(fixture.logins.count == 2)
    }

    @Test func publicOriginCanFinishInBrowserWithoutSubmittingAnyCode() async throws {
        let fixture = OAuthFixture()
        fixture.redirect = "https://gateway.example.invalid/oauth/mcp/callback"
        fixture.publicOrigin = true
        let service = try fixture.service()
        let snapshot = try await service.mcpInventory()
        guard case .redirect(let flow) = try await service.startMCPOAuth(name: "docs", from: snapshot) else {
            Issue.record("Expected browser link"); return
        }
        #expect(flow.usesPublicOrigin)
        fixture.authorized = true
        #expect(try await service.pollMCPOAuth(flow).servers.first?.signIn == .authorized)
        #expect(fixture.logins.count == 1)
    }

    @Test func staleServerAndUnverifiedReceiptCannotAuthorize() async throws {
        let fixture = OAuthFixture()
        let service = try fixture.service()
        let snapshot = try await service.mcpInventory()
        guard case .redirect(let flow) = try await service.startMCPOAuth(name: "docs", from: snapshot) else {
            Issue.record("Expected browser link"); return
        }
        fixture.hash = "two"
        await #expect(throws: WorkspaceClientError.conflict) {
            try await service.completeMCPOAuth(flow, callback: fixture.callback)
        }
        #expect(fixture.logins.count == 1)
        fixture.hash = "one"
        fixture.authorizeOnComplete = false
        await #expect(throws: WorkspaceClientError.outcomeUnknown) {
            try await service.completeMCPOAuth(flow, callback: fixture.callback)
        }
        #expect(fixture.logins.count == 2)
        fixture.current = false
        await #expect(throws: WorkspaceClientError.ownerChanged) { try await service.pollMCPOAuth(flow) }
    }

    @Test func OAuthNeverStartsWithoutSecureAdminAndSharedEnabledServer() async throws {
        for (admin, secure, supported) in [(false, true, true), (true, false, true), (true, true, false)] {
            let fixture = OAuthFixture()
            let service = try fixture.service(admin: admin, secure: secure, supported: supported)
            #expect(!service.supportsMCPOAuth)
            let snapshot = try await service.mcpInventory()
            await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
                try await service.startMCPOAuth(name: "docs", from: snapshot)
            }
            #expect(fixture.logins.isEmpty)
        }
        for (enabled, personal, profile) in [(false, false, false), (true, true, false), (true, false, true)] {
            let fixture = OAuthFixture()
            fixture.enabled = enabled; fixture.personal = personal; fixture.profile = profile
            let service = try fixture.service()
            let snapshot = try await service.mcpInventory()
            await #expect(throws: WorkspaceClientError.conflict) {
                try await service.startMCPOAuth(name: "docs", from: snapshot)
            }
            #expect(fixture.logins.isEmpty)
        }
    }

    @Test func disallowsInsecureOrMismatchedAuthorizationLinks() throws {
        let fixture = OAuthFixture()
        for url in ["http://accounts.example.invalid/authorize?state=secret",
                    "https://account:password@accounts.example.invalid/authorize",
                    "https://accounts.example.invalid/authorize?state=secret&redirect_uri=https://another.example.invalid/oauth/mcp/callback&response_type=code"] {
            fixture.authorizedURLOverride = url
            #expect(throws: WorkspaceClientError.invalidResponse) {
                try OpenClawMCP.OAuthAttempt(response: fixture.response(), name: "docs", socket: "one", hash: "one")
            }
        }
    }

}
