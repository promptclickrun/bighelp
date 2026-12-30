import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawProviderAccountsTests {
    typealias Accounts = OpenClawProviderAccounts
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    private static let offered: Object = [
        "provider": .string("openai"), "apiKeySupported": .boolean(true), "quickApiKeySetup": .boolean(true),
        "loginOptions": .array([.object(["id": .string("openai/openai"), "pluginId": .string("openai"),
            "brandId": .string("openai"), "label": .string("Codex login"), "kind": .string("device-code"), "featured": .boolean(true)])])
    ]
    private static let status: Object = [
        "providers": .array([.object(["provider": .string("openrouter"), "status": .string("static"),
            "displayName": .string("OpenRouter"), "profiles": .array([])])]),
        "providerCapabilities": .array([.object(offered), .object(["provider": .string("anthropic"),
            "apiKeySupported": .boolean(true), "quickApiKeySetup": .boolean(true)])])
    ]

    @Test func discoversConnectedAndAvailableProvidersWithoutGuessingSubscriptionAccess() throws {
        let rows = try Accounts.project(Self.status, plugins: [])
        #expect(rows.first?.id == "openrouter" && rows.first?.isConnected == true)
        let openai = try #require(rows.first { $0.id == "openai" })
        #expect(!openai.isConnected && openai.canAddKey && openai.choices.first?.kind == .deviceCode)
        let anthropic = try #require(rows.first { $0.id == "anthropic" })
        #expect(anthropic.choices.isEmpty && anthropic.canAddKey)
        #expect(!Accounts.catalogIsComplete(["pendingProviders": .array([.string("claude-cli")])], provider: "anthropic"))
        #expect(Accounts.catalogIsComplete(["pendingProviders": .array([.string("openai")])], provider: "anthropic"))
        #expect(!Accounts.catalogIsComplete(["refreshFailed": .boolean(true)], provider: "openai"))

        #expect(try Accounts.usableModels(["models": .array([
            .object(["provider": .string("anthropic"), "id": .string("api-only"), "available": .boolean(false)]),
            .object(["provider": .string("claude-cli"), "id": .string("subscription-model"), "available": .boolean(true)]),
            .object(["provider": .string("anthropic"), "id": .string("restricted"), "available": .boolean(true), "manualSelectionAllowed": .boolean(false)]),
            .object(["provider": .string("anthropic"), "id": .string("unknown")])])], provider: "anthropic") == ["claude-cli/subscription-model"])
    }

    @Test func remoteWizardAcceptsOnlyTheAdmittedSessionAndUserSelectedAnswers() throws {
        let session = UUID().uuidString
        let admission: Object = ["sessionId": .string(session), "done": .boolean(false), "status": .string("running")]
        #expect(try Accounts.progress(admission, session: session, initial: true).step == nil)
        #expect(throws: WorkspaceClientError.invalidResponse) {
            _ = try Accounts.progress(admission, session: UUID().uuidString, initial: true)
        }
        let step = try #require(Accounts.progress(["done": .boolean(false), "status": .string("running"),
            "step": .object(["type": .string("select"), "id": .string("step"),
                "options": .array([.object(["label": .string("Continue"), "value": .string("yes")])])])],
            session: session, initial: false).step)
        #expect(Accounts.validAnswer(.string("yes"), step: step))
        #expect(!Accounts.validAnswer(.string("invented"), step: step))
        #expect(throws: WorkspaceClientError.invalidResponse) {
            _ = try Accounts.safeURL(.string("http://127.0.0.1/auth"))
        }
        #expect(throws: WorkspaceClientError.invalidResponse) {
            _ = try Accounts.safeURL(.string("https://user:password@official.example/auth"))
        }
        #expect(try Accounts.safeURL(.string("https://github.com/login/device"))?.host == "github.com")
        #expect(try Accounts.progress(["done": .boolean(true), "status": .string("done")],
            session: session, initial: false).succeeded)
        #expect(!(try Accounts.progress(["done": .boolean(true), "status": .string("error")],
            session: session, initial: false).succeeded))
    }

    @Test func officialProviderActivationDoesNotRemoveOtherPluginsOrOverrideDenies() async throws {
        var denied = true
        var enabled = false
        var writes: [Object] = []
        let gateway = OpenClawGateway(scope: "provider-plugin") { method, params in
            switch method {
            case "plugins.list":
                return .object(["plugins": .array([.object(["id": .string("github-copilot"),
                    "name": .string("GitHub Copilot"), "origin": .string("bundled"), "category": .string("provider"),
                    "installed": .boolean(true), "enabled": .boolean(enabled)])]),
                    "mutationAllowed": .boolean(true), "generation": .integer(enabled ? 2 : 1)])
            case "config.get":
                return .object(["valid": .boolean(true), "sourceConfig": .object(["plugins": .object([
                    "allow": .array([.string("openai")]),
                    "deny": .array([.string(denied ? "github-copilot" : "untrusted")])])])])
            case "plugins.setEnabled":
                writes.append(params)
                enabled = true
                return .object(["ok": .boolean(true), "plugin": .object(["id": .string("github-copilot"), "enabled": .boolean(true)])])
            default: throw DirectHermesError.invalidResponse
            }
        }
        let methods = ["agents.list", "sessions.list", "chat.history", "plugins.list", "plugins.setEnabled", "config.get", "config.patch"]
        _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": .array([.string("operator.admin")])]),
                "features": .object(["methods": .array(methods.map(JSON.string))])])]))
        let service = OpenClawAdministration(gateway: gateway, profile: "default") { true }
        let review = try await service.pluginInventory()
        let entry = try #require(review.entries.first)
        await #expect(throws: WorkspaceClientError.unavailable(.policyRestricted)) {
            _ = try await service.prepareProviderPlugin(entry, from: review)
        }
        #expect(writes.isEmpty)
        denied = false
        _ = try await service.prepareProviderPlugin(entry, from: review)
        #expect(writes == [["pluginId": .string("github-copilot"), "enabled": .boolean(true)]])
        #expect(enabled)
    }

    @Test func sharedPrimaryLoginAndCatalogueReadbackDoNotChangeBotDefaultsOrCopySecrets() async throws {
        var calls: [(String, Object)] = []
        var admitted: String?
        let gateway = OpenClawGateway(scope: "providers") { method, params in
            calls.append((method, params))
            switch method {
            case "agents.list":
                return .object(["defaultId": .string("primary"), "agents": .array([
                    .object(["id": .string("primary")]), .object(["id": .string("other")])])])
            case "models.authStatus":
                #expect(params["agentId"] == .string("primary"))
                return .object(Self.status)
            case "models.authLogin":
                let session = try #require(params["sessionId"]?.string)
                admitted = session
                #expect(params == ["sessionId": .string(session), "authChoice": .string("openai/openai"), "agentId": .string("primary")])
                return .object(["sessionId": .string(session), "done": .boolean(false), "status": .string("running")])
            case "wizard.next":
                #expect(params["sessionId"]?.string == admitted)
                if params["answer"] == nil {
                    return .object(["done": .boolean(false), "step": .object(["type": .string("note"),
                        "id": .string("device"), "externalUrl": .string("https://auth.openai.com/device"),
                        "deviceCode": .object(["code": .string("FAKE-CODE")])])])
                }
                #expect(params["answer"] == .object(["stepId": .string("device"), "value": .null]))
                return .object(["done": .boolean(true), "status": .string("done")])
            case "models.list":
                #expect(params["view"] == .string("default"))
                let available = params["agentId"] == .string("primary")
                return .object(["models": .array([.object(["provider": .string("openai"), "id": .string("from-plan"),
                    "available": .boolean(available)])])])
            default: throw DirectHermesError.invalidResponse
            }
        }
        let methods = ["agents.list", "sessions.list", "chat.history", "models.authStatus", "models.authLogin",
                       "wizard.next", "wizard.cancel", "models.list"]
        _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": .array([.string("operator.admin")])]),
                "features": .object(["methods": .array(methods.map(JSON.string))])])]))
        let service = OpenClawAdministration(gateway: gateway, profile: "other") { true }
        let review = try await service.providerAccounts()
        #expect(review.agent == "primary" && review.canLogin)
        let choice = try #require(review.accounts.first(where: { $0.id == "openai" })?.choices.first)
        let session = UUID().uuidString
        let beforeRevision = gateway.modelCatalogRevision
        #expect(!(try await service.signInProvider(choice, reviewed: review, session: session).done))
        let step = try #require(try await service.advanceProviderSignIn(session: session, step: nil, answer: nil).step)
        #expect(step.code == "FAKE-CODE")
        #expect(try await service.advanceProviderSignIn(session: session, step: step, answer: .null).succeeded)
        #expect(gateway.modelCatalogRevision != beforeRevision)
        let models = try await service.providerModels("openai", refresh: true)
        #expect(models.first(where: { $0.id == "primary" })?.models == ["openai/from-plan"])
        #expect(models.first(where: { $0.id == "other" })?.models.isEmpty == true)
        #expect(!calls.contains { ["agents.update", "config.patch", "models.authSetApiKey"].contains($0.0) })
    }
}
