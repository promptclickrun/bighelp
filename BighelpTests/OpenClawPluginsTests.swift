import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawPluginsTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    @MainActor
    private final class Fixture {
        var methodLog: [String] = []
        var writes: [Object] = []
        var current = true
        var generation = 1
        var mutable = true
        var acknowledgeOnly = false
        var installed = false
        var enabled = false

        func client(admin: Bool = true) throws -> OpenClawAdministration {
            let gateway = OpenClawGateway(scope: "plugins") { [self] method, params in
                methodLog.append(method)
                switch method {
                case "plugins.list":
                    let wiki: Object = [
                        "id": .string("memory-wiki"), "name": .string("Wiki"), "origin": .string("bundled"),
                        "installed": .boolean(true), "enabled": .boolean(enabled), "removable": .boolean(true)
                    ]
                    let offer: Object = [
                        "id": .string("diffs"), "name": .string("Diffs"), "origin": .string("official"),
                        "packageName": .string("@openclaw/diffs"), "version": .string("1"),
                        "installed": .boolean(installed), "enabled": .boolean(installed), "removable": .boolean(installed),
                        "install": .object(["source": .string("official"), "pluginId": .string("diffs")])
                    ]
                    return .object(["plugins": .array([.object(wiki), .object(offer)]),
                                    "mutationAllowed": .boolean(mutable), "generation": .integer(generation)])
                case "plugins.inspect":
                    return .object(["ok": .boolean(true), "plugin": .object(["id": .string("memory-wiki")]),
                        "overview": .object(["capabilities": .object(["contracts": .object([
                            "tools": .array([.string("wiki_get")])])])]),
                        "grants": .object(["hooks": .object(["allowConversationAccess": .object(["effective": .boolean(false)])])])])
                case "plugins.setEnabled", "plugins.install", "plugins.uninstall":
                    writes.append(params)
                    let id = try #require(params["pluginId"])
                    if !acknowledgeOnly {
                        generation += 1
                        if method == "plugins.setEnabled" { enabled = params["enabled"] == .boolean(true) }
                        else { installed = method == "plugins.install" }
                    }
                    return .object(["ok": .boolean(true), "pluginId": id, "plugin": .object(["id": id]),
                                    "restartRequired": .boolean(true)])
                default: throw DirectHermesError.invalidResponse
                }
            }
            let scopes = admin ? ["operator.admin"] : ["operator.read", "operator.write"]
            let methods = ["agents.list", "sessions.list", "chat.history", "plugins.list", "plugins.inspect",
                           "plugins.setEnabled", "plugins.install", "plugins.uninstall"]
            _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
                "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                    "auth": .object(["role": .string("operator"), "scopes": .array(scopes.map(JSON.string))]),
                    "features": .object(["methods": .array(methods.map(JSON.string))])])]))
            return OpenClawAdministration(gateway: gateway, profile: "default") { self.current }
        }
    }

    @Test func operatorCanBrowseAndInspectWithoutRegistryOrAdministration() async throws {
        let fixture = Fixture()
        let service = try fixture.client(admin: false)
        let inventory = try await service.pluginInventory()
        #expect(inventory.entries.map(\.id) == ["diffs", "memory-wiki"])
        let wiki = try #require(inventory.entries.last)
        #expect(inventory.actions(wiki, methods: service.gateway.methods).isEmpty)
        let projection = try await service.gateway.workspace.plugins()
        let entries = try #require(projection.object?["plugins"]?.array)
        #expect(entries.count == 1)
        #expect(entries.first?.object?["status"] == .string("Disabled"))
        #expect(entries.first?.object?["version"] == .string(""))
        let details = try await service.inspectPlugin(wiki)
        #expect(details.tools == ["wiki_get"])
        #expect(details.conversationAccess == false)
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            _ = try await service.changePlugin(wiki, action: .enable, from: inventory)
        }
        #expect(fixture.methodLog == ["plugins.list", "plugins.list", "plugins.inspect"])
    }

    @Test func changesRespectAllowlistOfficialSourceAndBundledOwnership() async throws {
        let fixture = Fixture()
        let service = try fixture.client()
        let initial = try await service.pluginInventory()
        let wiki = try #require(initial.entries.last)
        #expect(initial.actions(wiki, methods: service.gateway.methods) == [.enable])
        let (enabled, restart) = try await service.changePlugin(wiki, action: .enable, from: initial)
        #expect(restart && enabled.entries.last?.enabled == true)
        #expect(fixture.writes.first == ["pluginId": .string("memory-wiki"), "enabled": .boolean(true),
                                         "allowlistPolicy": .string("preserve")])
        let offer = try #require(enabled.entries.first)
        let (installed, _) = try await service.changePlugin(offer, action: .install, from: enabled)
        #expect(fixture.writes.last == ["pluginId": .string("diffs"), "source": .string("official")])
        let diffs = try #require(installed.entries.first)
        let (removed, _) = try await service.changePlugin(diffs, action: .remove, from: installed)
        #expect(removed.entries.first?.installed == false)
        #expect(fixture.writes.last == ["pluginId": .string("diffs"), "exactOnly": .boolean(true)])
    }

    @Test func staleReviewAndUnverifiedWritesCannotAdvance() async throws {
        let fixture = Fixture()
        let service = try fixture.client()
        let review = try await service.pluginInventory()
        let wiki = try #require(review.entries.last)
        fixture.mutable = false
        await #expect(throws: WorkspaceClientError.conflict) {
            _ = try await service.changePlugin(wiki, action: .enable, from: review)
        }
        fixture.mutable = true
        fixture.generation += 1
        await #expect(throws: WorkspaceClientError.conflict) {
            _ = try await service.changePlugin(wiki, action: .enable, from: review)
        }
        let fresh = try await service.pluginInventory()
        #expect(fixture.writes.isEmpty)
        fixture.acknowledgeOnly = true
        await #expect(throws: WorkspaceClientError.outcomeUnknown) {
            _ = try await service.changePlugin(wiki, action: .enable, from: fresh)
        }
        fixture.current = false
        await #expect(throws: WorkspaceClientError.ownerChanged) {
            _ = try await service.changePlugin(wiki, action: .enable, from: fresh)
        }
        #expect(fixture.writes.count == 1)
    }
}
