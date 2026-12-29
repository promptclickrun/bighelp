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

    // MARK: The Bighelp plugin's own tools

    /// `native/context` as the plugin answered it on a real Gateway, cut to the features this reads.
    private func plugin(_ features: [String], unavailable: String = "", openClaw: Bool = true) throws -> DirectHermesNativeContext {
        let listed = (["native-context-v1", "serving-profile-v1"] + features).map { "\"\($0)\"" }.joined(separator: ",")
        let body = #"{"schemaVersion":1,"pluginVersion":"3.59.0","runtimeId":"fe24de2ec26c4b229005d52a4738a9a1","servingProfileId":"default","principal":null,"features":["# + listed + "]\(unavailable)}"
        let owner = WorkspaceOwner(
            authority: try openClaw ? .direct(endpointIdentity: "https://gateway.example", providerID: "openclaw", userID: "device")
                : .dashboard(endpointIdentity: "https://host.example"),
            authenticationGeneration: UUID(), connectionGeneration: UUID())
        let url = try #require(URL(string: "https://gateway.example/api/plugins/loopdy/native/context"))
        let answer = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
            "Content-Type": "application/json", "Cache-Control": "no-store",
            "ETag": "\"sha256:" + String(repeating: "a", count: 64) + "\""]))
        return try DirectHermesNativeContext(response: .init(http: answer, body: Data(body.utf8)), owner: owner, openClaw: openClaw)
    }

    @Test func aGatewayThatKeepsThePluginsToolsFromTheBotsSaysWhatToChange() throws {
        let off = #","unavailable":{"bighelp-openclaw-tools-v1":"tools_not_allowed"}"#
        #expect(try plugin(["bighelp-openclaw-cards-v1"], unavailable: off).openClawToolsNote
            == "The Bighelp plugin is on, but its tools are off, so bots can't show cards or use this device. On the computer, "
            + "add \"bighelp\" to tools.alsoAllow in openclaw.json and restart the Gateway.")
        // A reason this build doesn't know names no step that may be the wrong one.
        let other = #","unavailable":{"bighelp-openclaw-tools-v1":"something_else"}"#
        #expect(try plugin(["bighelp-openclaw-cards-v1"], unavailable: other).openClawToolsNote
            == "The Bighelp plugin is on, but its tools are off, so bots can't show cards or use this device.")
        // On, as the same Gateway answered after the change.
        #expect(try plugin(["bighelp-openclaw-cards-v1", "bighelp-openclaw-tools-v1"]).openClawToolsNote == nil)
        // A plugin from before it said so, and one with something else missing: nothing is broken.
        #expect(try plugin(["bighelp-openclaw-cards-v1"]).openClawToolsNote == nil)
        #expect(try plugin(["bighelp-openclaw-cards-v1"], unavailable: #","unavailable":{"native-workflows-v1":"not_posix"}"#)
            .openClawToolsNote == nil)
        #expect(try plugin([], unavailable: off, openClaw: false).openClawToolsNote == nil)
    }
    // MARK: The computer's page after a restart

    /// Answers for the page's two reads, one after another; the last goes on. Nil is a read that failed.
    @MainActor
    private final class Answers<Value> {
        var left: [Value?]
        private(set) var reads = 0
        init(_ answers: [Value?]) { left = answers }
        func next() throws -> Value {
            reads += 1
            guard let answer = left.count > 1 ? left.removeFirst() : left.first ?? nil else {
                throw WorkspaceClientError.transportUnavailable
            }
            return answer
        }
    }

    private static let running = OpenClawAdministration.GatewayFacts(version: "2026.12.22", updateAvailable: nil, canRestart: true)

    /// A restarted Gateway takes connections three to five seconds before the plugin's route answers. The
    /// route said 503 until then, the page took that for "nothing is wrong", and the note went away for good.
    @Test func aRestartKeepsTheNoteUntilThePluginAnswersAgain() async throws {
        let off = try plugin([], unavailable: #","unavailable":{"bighelp-openclaw-tools-v1":"tools_not_allowed"}"#)
        let on = try plugin(["bighelp-openclaw-tools-v1"])
        let status = OpenClawGatewayStatus()
        status.wait = .milliseconds(1)
        let facts = Answers([Self.running]), context = Answers<DirectHermesNativeContext?>([off])
        func connect() async { await status.read(facts: { try facts.next() }, plugin: { try context.next() }) }
        await connect()
        #expect(status.facts == Self.running && status.toolsNote == off.openClawToolsNote)
        #expect(facts.reads == 1 && context.reads == 1)

        // Restarted without the change: the first reads fail, and the note never goes.
        context.left = [nil, nil, nil, off]
        await connect()
        #expect(status.toolsNote == off.openClawToolsNote)
        // Each is asked until it answered, and not again.
        #expect(facts.reads == 2 && context.reads == 5)

        // Restarted with the change.
        context.left = [nil, on]
        await connect()
        #expect(status.toolsNote == nil && context.reads == 7)

        // Without the plugin there is nothing to say either.
        context.left = [off]
        await connect()
        context.left = [.some(nil)]
        await connect()
        #expect(status.toolsNote == nil && context.reads == 9)
    }

    @Test func aPageThatGetsNoAnswerKeepsWhatItKnewAndStopsAsking() async throws {
        let off = try plugin([], unavailable: #","unavailable":{"bighelp-openclaw-tools-v1":"tools_not_allowed"}"#)
        let status = OpenClawGatewayStatus()
        let usual = status.wait
        status.wait = .milliseconds(1)
        let facts = Answers([Self.running]), context = Answers<DirectHermesNativeContext?>([off])
        await status.read(facts: { try facts.next() }, plugin: { try context.next() })
        facts.left = [nil]
        context.left = [nil]
        await status.read(facts: { try facts.next() }, plugin: { try context.next() })
        #expect(status.facts == Self.running && status.toolsNote == off.openClawToolsNote)
        #expect(facts.reads == context.reads)
        #expect(usual * (context.reads - 2) >= .seconds(10) && usual * (context.reads - 2) <= .seconds(20))

        // The page closed, or the connection went: a read that comes in late changes nothing.
        let left = Task { @MainActor in
            await status.read(facts: { try? await Task.sleep(for: .seconds(30)); return .init(version: "late", updateAvailable: nil, canRestart: false) },
                              plugin: { try context.next() })
        }
        let before = context.reads
        try await Task.sleep(for: .milliseconds(20))
        left.cancel()
        await left.value
        #expect(status.facts == Self.running && context.reads == before)
    }

    /// Restart Gateway says it is restarting only when it asked for one, and only until it is back.
    @Test func restartSaysWhatHappenedAndGoesQuietOnceTheGatewayIsBack() async {
        let status = OpenClawGatewayStatus()
        status.wait = .zero
        await status.restart(nil)
        #expect(status.note == "Not connected. Try again when this computer is connected.")
        await status.restart { throw DirectHermesError.disconnected(outcomeUnknown: true) }
        #expect(status.note == "The Gateway did not confirm the restart.")
        await status.restart {}
        #expect(status.note == "The Gateway is restarting. Bighelp connects again by itself.")
        await status.read(facts: { .init(version: "2026.12.22", updateAvailable: nil, canRestart: true) }, plugin: { nil })
        #expect(status.note == nil && status.facts?.version == "2026.12.22")
    }
}
