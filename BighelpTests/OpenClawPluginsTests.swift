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

    @Test func bighelpSetupDoesNotTurnAnOpenPolicyIntoAnAllowlist() throws {
        let empty = try OpenClawBighelpSetup.plan([:])
        #expect(empty.patch["plugins"]?.object?["allow"] == nil)
        #expect(empty.patch["tools"]?.object?["allow"] == nil)
        #expect(empty.patch["tools"]?.object?["alsoAllow"] == .array([.string("bighelp")]))
        #expect(empty.patch["plugins"]?.object?["entries"]?.object?["bighelp"]?.object?["hooks"]?.object?["allowConversationAccess"] == .boolean(true))
        #expect(!empty.blocked)

        let existing: Object = [
            "plugins": .object(["allow": .array([.string("openai"), .string("talk-voice")]),
                "deny": .array([.string("untrusted")])]),
            "tools": .object(["alsoAllow": .array([.string("exec"), .string("web_fetch")]),
                "deny": .array([.string("iphone_photos")])]),
            "agents": .object(["entries": .object(["restricted": .object(["tools": .object([
                "allow": .array([.string("read_file")]), "deny": .array([.string("iphone_health")])])]),
                "ordinary": .object(["name": .string("ordinary")])])])
        ]
        let plan = try OpenClawBighelpSetup.plan(existing)
        #expect(plan.patch["plugins"]?.object?["allow"] == .array([.string("openai"), .string("talk-voice"), .string("bighelp")]))
        #expect(plan.patch["plugins"]?.object?["deny"] == nil)
        #expect(plan.patch["tools"]?.object?["alsoAllow"] == .array([.string("exec"), .string("web_fetch"), .string("bighelp")]))
        #expect(plan.patch["tools"]?.object?["deny"] == nil)
        let agents = plan.patch["agents"]?.object?["entries"]?.object
        #expect(agents?["ordinary"] == nil)
        #expect(agents?["restricted"]?.object?["tools"]?.object?["allow"] == .array([.string("read_file"), .string("bighelp")]))
        #expect(agents?["restricted"]?.object?["tools"]?.object?["deny"] == nil)
        #expect(plan.retainedRestrictions)
        #expect(try OpenClawBighelpSetup.plan(["plugins": .object(["deny": .array([.string("bighelp")])])]).blocked)
        #expect(try OpenClawBighelpSetup.plan(["plugins": .object(["enabled": .boolean(false)])]).blocked)
    }

    @MainActor
    private final class SetupFixture {
        var installed = false
        var enabled = false
        var revision = 1
        var source: Object = ["plugins": .object(["allow": .array([.string("openai")])]),
            "tools": .object(["alsoAllow": .array([.string("web_fetch")])])]
        var writes: [(String, Object)] = []
        let token = String(repeating: "a", count: 64)
        var unexpectedCapability = false
        var enableBusy = false
        var changeDuringInstall = false
        var rejectInstall = false

        static func merge(_ change: Object, into source: inout Object) {
            for (key, value) in change {
                if let objects = value.object {
                    var previous = source[key]?.object ?? [:]
                    merge(objects, into: &previous)
                    source[key] = .object(previous)
                } else { source[key] = value }
            }
        }

        func service() throws -> OpenClawAdministration {
            let gateway = OpenClawGateway(scope: "bighelp-setup") { [self] method, params in
                switch method {
                case "plugins.list":
                    let row: Object = ["id": .string("bighelp"), "name": .string("Bighelp"),
                        "packageName": .string("@bighelp/openclaw"), "installed": .boolean(installed),
                        "enabled": .boolean(enabled)]
                    return .object(["plugins": .array(installed ? [.object(row)] : []),
                                    "generation": .integer(revision), "mutationAllowed": .boolean(true)])
                case "config.get":
                    return .object(["valid": .boolean(true), "hash": .string(String(revision)), "sourceConfig": .object(source)])
                case "plugins.install":
                    writes.append((method, params))
                    #expect(params["enable"] == .boolean(false))
                    if rejectInstall {
                        throw DirectHermesError.rpcRejected(code: -32000, message: HermesRefusalMessage(
                            "Plugin requires capability consent", openClaw: true))
                    }
                    if changeDuringInstall {
                        revision += 1
                        throw DirectHermesError.rpcRejected(code: -32000, message: HermesRefusalMessage(
                            "Busy", openClaw: true, unacceptedMutationRetryMilliseconds: 1))
                    }
                    installed = true; revision += 1
                    return .object(["ok": .boolean(true), "plugin": .object(["id": .string("bighelp")])])
                case "plugins.inspect":
                    let tools = OpenClawBighelpSetup.reviewedTools.sorted().map(JSON.string)
                    let contracts = ["conversationAccess: read", "gatewayMethodDispatch: authenticated-request"] +
                        OpenClawBighelpSetup.reviewedTools.sorted().map { "tools: " + $0 }
                    let declared: Object = ["channels": .array([]), "providers": .array(unexpectedCapability ? [.string("unexpected")] : []), "tools": .array(tools),
                        "contracts": .array(contracts.map(JSON.string)), "hooks": .array([]), "mcpServers": .array([]),
                        "cliCommands": .array([]), "cliBackends": .array([]), "skills": .array([.string("openclaw/skills")]),
                        "dangerousConfigFlags": .array([])]
                    return .object(["ok": .boolean(true), "plugin": .object(["id": .string("bighelp"), "installed": .boolean(true)]),
                                    "reviewToken": .string(token), "declared": .object(declared)])
                case "plugins.setEnabled":
                    writes.append((method, params))
                    #expect(params["acknowledgeCapabilities"] == .object(["reviewToken": .string(token)]))
                    if enableBusy {
                        enableBusy = false
                        throw DirectHermesError.rpcRejected(code: -32000, message: HermesRefusalMessage(
                            "Another plugin operation is running", openClaw: true, unacceptedMutationRetryMilliseconds: 1))
                    }
                    enabled = true; revision += 1
                    Self.merge(["plugins": .object(["allow": .array([.string("openai"), .string("bighelp")])])], into: &source)
                    return .object(["ok": .boolean(true), "plugin": .object(["id": .string("bighelp")])])
                case "config.patch":
                    writes.append((method, params))
                    #expect(params["baseHash"] == .string(String(revision)))
                    let raw = try #require(params["raw"]?.string)
                    let change = try JSONDecoder().decode(Object.self, from: Data(raw.utf8))
                    Self.merge(change, into: &source); revision += 1
                    return .object(["ok": .boolean(true)])
                default: throw DirectHermesError.invalidResponse
                }
            }
            _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
                "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                    "auth": .object(["role": .string("operator"), "scopes": .array([.string("operator.admin")])]),
                    "features": .object(["methods": .array((Array(OpenClawBighelpSetup.methods) + ["agents.list",
                        "sessions.list", "chat.history"]).map(JSON.string))])])]))
            return .init(gateway: gateway, profile: "default") { true }
        }
    }

    @Test func oneReviewedActionInstallsAndEnablesOnlyBighelp() async throws {
        let fixture = SetupFixture()
        let service = try fixture.service()
        let review = try await service.bighelpSetupReview()
        #expect(review.canChange && review.needsChange && !review.installed)
        try await service.installAndEnableBighelp(review: review)
        #expect(fixture.writes.map(\.0) == ["plugins.install", "plugins.setEnabled", "config.patch"])
        // Stock 2026.12.24 declared-surface SHA-256 for the reviewed Git package.
        let digest = "1b9a529792488ae8784d85991a3169d1f4f4383e4fef7b9b9681375a4ee1431b"
        #expect(fixture.writes.first?.1 == [
            "source": .string("git"), "spec": .string(OpenClawBighelpSetup.source), "enable": .boolean(false),
            "acknowledgeCapabilities": .object(["reviewToken": .string(digest)])])
        #expect(fixture.source["tools"]?.object?["alsoAllow"] == .array([.string("web_fetch"), .string("bighelp")]))
        #expect(fixture.source["plugins"]?.object?["allow"] == .array([.string("openai"), .string("bighelp")]))
        let after = try await service.bighelpSetupReview()
        #expect(after.installed && after.enabled && !after.needsChange)
    }

    @Test func refusedInstallNeverRetriesWithBroaderConsent() async throws {
        let fixture = SetupFixture()
        fixture.rejectInstall = true
        let service = try fixture.service()
        let review = try await service.bighelpSetupReview()
        #expect(fixture.writes.isEmpty)
        await #expect(throws: WorkspaceClientError.outcomeUnknown) {
            try await service.installAndEnableBighelp(review: review)
        }
        #expect(fixture.writes.map(\.0) == ["plugins.install"])
        #expect(!fixture.installed && !fixture.enabled)
    }

    @Test func changedInventoryWhileBusyRequiresAnotherReview() async throws {
        let fixture = SetupFixture()
        fixture.changeDuringInstall = true
        let service = try fixture.service()
        let review = try await service.bighelpSetupReview()
        await #expect(throws: WorkspaceClientError.conflict) {
            try await service.installAndEnableBighelp(review: review)
        }
        #expect(fixture.writes.map(\.0) == ["plugins.install"])
    }

    @Test func onlyAnExplicitlyUnacceptedActivationIsRetried() async throws {
        let fixture = SetupFixture()
        fixture.enableBusy = true
        let service = try fixture.service()
        let review = try await service.bighelpSetupReview()
        try await service.installAndEnableBighelp(review: review)
        #expect(fixture.writes.map(\.0) == ["plugins.install", "plugins.setEnabled", "plugins.setEnabled", "config.patch"])
        #expect(fixture.enabled)
    }

    @Test func aChangedDeclaredSurfaceStaysDisabled() async throws {
        let fixture = SetupFixture()
        fixture.unexpectedCapability = true
        let service = try fixture.service()
        let review = try await service.bighelpSetupReview()
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            try await service.installAndEnableBighelp(review: review)
        }
        #expect(fixture.installed && !fixture.enabled)
        #expect(fixture.writes.map(\.0) == ["plugins.install"])
    }

    @Test func staleOrExplicitlyDeniedSetupDoesNotChangeTheGateway() async throws {
        let fixture = SetupFixture()
        let service = try fixture.service()
        let review = try await service.bighelpSetupReview()
        fixture.revision += 1
        await #expect(throws: WorkspaceClientError.conflict) { try await service.installAndEnableBighelp(review: review) }
        SetupFixture.merge(["plugins": .object(["deny": .array([.string("bighelp")])])], into: &fixture.source)
        let denied = try await service.bighelpSetupReview()
        #expect(denied.plan.blocked)
        await #expect(throws: WorkspaceClientError.conflict) { try await service.installAndEnableBighelp(review: denied) }
        #expect(fixture.writes.isEmpty)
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
            == "The Bighelp plugin is on, but its tools are off, so bots can't show cards or use this device. "
            + "Choose Enable Bighelp plugin on this computer’s page.")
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

extension OpenClawPluginsTests {
    @Test func discoveryPreservesNativeTaxonomyAndFilterBoundCursor() throws {
        typealias C = OpenClawDiscovery
        let request = C.Query(kind: .plugin, feed: .all, term: "", category: "channels")
        let payload: Object = ["items": .array([]), "nextCursor": .string("opaque==")]
        let page = try C.Page(payload, query: request, agent: nil)
        #expect(page.items.isEmpty && page.cursor == "opaque==")
        #expect(try request.params(agent: nil, cursor: page.cursor)["category"] == .string("channels"))
        #expect(try request.params(agent: nil, cursor: page.cursor)["intent"] == .string("all"))
        let taxonomy: Object = ["categories": .array([.object(["slug": .string("channels"),
            "label": .string("Channels"), "description": .string("Messages"), "icon": .string("message-circle"), "order": .integer(0)])])]
        #expect(try C.categories(taxonomy).first?.label == "Channels")
    }

    @Test func discoveryRejectsDifferentAgentAndDoesNotInventTrustOrStatus() throws {
        typealias C = OpenClawDiscovery
        let row: Object = ["kind": .string("skill"), "registry": .string("clawhub"), "id": .string("@a/a"), "installRef": .string("@a/a"),
            "catalog": .object(["name": .string("A"), "official": .boolean(false), "categories": .array([])]),
            "local": .object(["agentId": .string("one"), "installed": .boolean(true), "enabled": .boolean(true), "eligible": .boolean(false)])]
        let request = C.Query(kind: .skill, feed: .all, term: "", category: nil)
        let payload: Object = ["items": .array([.object(row)]), "mode": .string("catalog")]
        #expect(throws: WorkspaceClientError.invalidResponse) { try C.Page(payload, query: request, agent: "other") }
        let page = try C.Page(payload, query: request, agent: "one")
        let item = try #require(page.items.first)
        #expect(item.official == false && item.installed == true && item.eligible == false)
        #expect(item.categories.isEmpty)
        #expect(C.matches(item, status: .installed, officialOnly: false))
        #expect(C.matches(item, status: .enabled, officialOnly: false))
        #expect(!C.matches(item, status: .available, officialOnly: false))
        #expect(!C.matches(item, status: .installed, officialOnly: true))
    }

}

extension OpenClawPluginsTests {
    @Test func discoverySkillReviewAllowsKnownRegistryButNeverAnUnreviewedOrBlockedRelease() throws {
        typealias C = OpenClawDiscovery
        let query = C.Query(kind: .skill, feed: .all, term: "", category: nil)
        let row: Object = ["kind": .string("skill"), "registry": .string("https://clawhub.ai"),
            "id": .string("@publisher/fixture"), "installRef": .string("@publisher/fixture"),
            "catalog": .object(["name": .string("Fixture"), "official": .boolean(false), "categories": .array([.string("research")]),
                "latestVersion": .string("1.2.3")]),
            "local": .object(["agentId": .string("one"), "installed": .boolean(false), "enabled": .boolean(false), "eligible": .boolean(false)])]
        let item = try C.Item(row, query: query, agent: "one")
        var response: Object = ["installRef": .string(item.ref), "source": .string("clawhub"),
            "selectedRelease": .object(["version": .string("1.2.3")]),
            "downloadability": .object(["status": .string("unknown")]),
            "card": .object(["content": .string("Fixture review")]),
            "security": .object(["status": .string("available"), "scanStatus": .string("clean"),
                "hasScanResult": .boolean(true), "hasWarnings": .boolean(false)])]
        let review = try C.Detail(item: item, payload: response)
        #expect(review.canInstall)
        response["moderation"] = .object(["isMalwareBlocked": .boolean(true)])
        #expect(try C.Detail(item: item, payload: response).canInstall == false)
        response.removeValue(forKey: "moderation")
        response["selectedRelease"] = .object(["version": .string("1.2.4")])
        #expect(try C.Detail(item: item, payload: response).matchesReview(review) == false)
        response["security"] = .object(["status": .string("unavailable")])
        #expect(try C.Detail(item: item, payload: response).canInstall == false)
    }

    @Test func nativeSkillCategorySearchDoesNotClaimLocalInstallStateOrReuseUnrelatedCursor() throws {
        typealias C = OpenClawDiscovery
        let query = C.Query(kind: .skill, feed: .all, term: "", category: "development")
        let page = try C.Page(["results": .array([.object([
            "registry": .string("https://clawhub.ai"), "installRef": .string("@publisher/fixture"),
            "displayName": .string("Fixture"), "categories": .array([.string("development")]),
            "official": .boolean(false)])]), "nextCursor": .string("more-category-results")],
            query: query, agent: "one")
        let item = try #require(page.items.first)
        #expect(item.installed == nil && item.eligible == nil && item.installable == false)
        #expect(C.availableSorts(page.items) == [.registry, .name])
        #expect(C.matches(item, status: .all, officialOnly: false))
        #expect(!C.matches(item, status: .available, officialOnly: false))
        #expect(C.sortedInstalled(["Zulu", "Alpha"], by: .name, name: { $0 }) == ["Alpha", "Zulu"])
        #expect(C.sortedInstalled(["Zulu", "Alpha"], by: .registry, name: { $0 }) == ["Zulu", "Alpha"])
        #expect(query.method == "skills.search")
        #expect(try query.params(agent: "one", cursor: page.cursor) == [
            "limit": .integer(40), "category": .string("development"), "cursor": .string("more-category-results")])
        let textQuery = C.Query(kind: .skill, feed: .all, term: "fixture", category: nil)
        #expect(throws: WorkspaceClientError.invalidRequest) {
            try textQuery.params(agent: "one", cursor: page.cursor)
        }
    }
}

extension OpenClawPluginsTests {
    @Test func scopedSkillInstallUsesReviewedVersionAndReadbackOnly() async throws {
        typealias C = OpenClawDiscovery
        var installed = false
        var calls: [Object] = []
        let detail: Object = ["installRef": .string("@fixture/example"), "source": .string("clawhub"),
            "selectedRelease": .object(["version": .string("1.0.0")]),
            "downloadability": .object(["status": .string("downloadable")]),
            "card": .object(["content": .string("Synthetic fixture only")]),
            "security": .object(["status": .string("available"), "scanStatus": .string("clean"),
                "hasScanResult": .boolean(true), "hasWarnings": .boolean(false)])]
        func row(_ deployed: Bool) -> Object {
            ["kind": .string("skill"), "registry": .string("https://clawhub.ai"),
                "id": .string("@fixture/example"), "installRef": .string("@fixture/example"),
                "catalog": .object(["name": .string("Example"), "official": .boolean(true), "categories": .array([.string("research")]),
                    "latestVersion": .string("1.0.0")]),
                "local": .object(["agentId": .string("studio"), "installed": .boolean(deployed), "enabled": .boolean(deployed),
                    "eligible": .boolean(deployed)])]
        }
        let gateway = OpenClawGateway(scope: "discovery-fixture") { method, params in
            switch method {
            case "agents.list":
                return .object(["defaultId": .string("main"), "agents": .array([
                    .object(["id": .string("main")]), .object(["id": .string("studio")])])])
            case "skills.detail": return .object(detail)
            case "skills.install":
                calls.append(params)
                installed = true
                return .object(["ok": .boolean(true)])
            case "catalog.browse":
                #expect(params["agentId"] == .string("studio"))
                return .object(["mode": .string("search"), "items": .array([.object(row(installed))])])
            default: throw DirectHermesError.invalidResponse
            }
        }
        let methods = ["agents.list", "sessions.list", "chat.history", "skills.detail", "skills.install", "catalog.browse"]
        _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": .array([.string("operator.admin")])]),
                "features": .object(["methods": .array(methods.map(JSON.string))])])]))
        let service = OpenClawAdministration(gateway: gateway, profile: "studio") { true }
        let listing = try C.Item(row(false), query: .init(kind: .skill, feed: .all, term: "", category: nil), agent: "studio")
        let reviewed = try await service.discoveryDetail(listing)
        try await service.installDiscoverySkill(reviewed)
        #expect(calls == [["source": .string("clawhub"), "slug": .string("@fixture/example"), "version": .string("1.0.0"),
            "agentId": .string("studio"), "force": .boolean(false), "timeoutMs": .integer(180_000)]])
    }
}

extension OpenClawPluginsTests {
    /// The stock ClawHub Obsidian listing has a package-qualified suggestion
    /// ID; after install the native manifest ID is "obsidian".
    @Test func officialObsidianCatalogReconcilesManifestIDAndCurrentInstalledState() async throws {
        typealias C = OpenClawDiscovery
        let ref = "ch_QG9ic2lkaWFuL29ic2lkaWFu"
        let package = "@obsidian/obsidian"
        let version = "1.2.4"
        let query = C.Query(kind: .plugin, feed: .all, term: "Obsidian", category: nil)
        var stage = 0
        var writes: [Object] = []
        var author = "obsidian"
        var active = true

        func row() -> Object {
            let local: Object = stage == 0
                ? ["present": .boolean(true), "installed": .boolean(false), "enabled": .boolean(false),
                   "state": .string("not-installed"), "pluginId": .string(package), "action": .string("install"),
                   "install": .object(["source": .string("official"), "pluginId": .string(package)])]
                : ["present": .boolean(true), "installed": .boolean(true), "enabled": .boolean(stage == 2),
                   "state": .string(stage == 2 ? "enabled" : "disabled"), "pluginId": .string("obsidian"), "action": .string("manage")]
            return ["id": .string(ref), "catalog": .object(["name": .string("Obsidian"), "author": .string(author),
                "packageName": .string(package), "official": .boolean(true), "categories": .array([.string("documents-files")]),
                "latestVersion": .string(version)]), "local": .object(local)]
        }

        func inventoryRow() -> Object {
            var result: Object = ["id": .string(stage == 0 ? package : "obsidian"), "name": .string("Obsidian"),
                "origin": .string(stage == 0 ? "official" : "global"), "catalogId": .string(ref),
                "version": .string(version), "installed": .boolean(stage > 0), "enabled": .boolean(stage == 2)]
            // Installed Obsidian is a skill-only bundle, so stock Gateway no
            // longer returns packageName. Its stable catalogId binds identity.
            if stage == 0 { result["packageName"] = .string(package) }
            return result
        }

        let gateway = OpenClawGateway(scope: "catalog-obsidian") { method, params in
            switch method {
            case "agents.list": return .object(["defaultId": .string("main"), "agents": .array([.object(["id": .string("main")])])])
            case "plugins.catalog.browse": return .object(["items": .array([.object(row())])])
            case "plugins.catalog.get":
                #expect(params == ["id": .string(ref), "version": .string(version)])
                return .object(["plugin": .object(row()), "detail": .object([
                    "origin": .string("clawhub"), "packageName": .string(package),
                    "selectedRelease": .object(["version": .string(version)]),
                    "security": .object(["status": .string("clean"), "verdict": .string("benign")]),
                    "downloadability": .object(["status": .string("unknown")])])])
            case "config.get":
                return .object(["valid": .boolean(true), "sourceConfig": .object(["plugins": .object([
                    "allow": .array([.string("existing")]), "deny": .array([.string("unrelated")])])])])
            case "plugins.list": return .object(["mutationAllowed": .boolean(true), "generation": .integer(stage), "plugins": .array([.object(inventoryRow())])])
            case "plugins.install":
                #expect(params == ["source": .string("clawhub"), "packageName": .string(package),
                                   "version": .string(version), "enable": .boolean(false)])
                writes.append(params); stage = 1
                return .object(["ok": .boolean(true), "plugin": .object(inventoryRow()), "restartRequired": .boolean(false)])
            case "plugins.setEnabled":
                #expect(params == ["pluginId": .string("obsidian"), "enabled": .boolean(true)])
                writes.append(params); stage = 2
                return .object(["ok": .boolean(true), "plugin": .object(inventoryRow()), "restartRequired": .boolean(false)])
            case "skills.status":
                return .object(["agentId": .string("main"), "skills": .array([.object(["name": .string("obsidian-markdown"),
                    "skillKey": .string("obsidian-markdown"), "eligible": .boolean(stage == 2)])])])
            case "tools.catalog":
                return .object(["agentId": .string("main"), "groups": .array([.object(["id": .string("files"), "label": .string("Files"),
                    "tools": .array([.object(["id": .string("read"), "label": .string("Read")])])])])])
            default: throw WorkspaceClientError.invalidResponse
            }
        }
        let methods = ["agents.list", "sessions.list", "chat.history", "plugins.catalog.browse", "plugins.catalog.get",
                       "plugins.install", "plugins.setEnabled", "plugins.list", "config.get", "config.patch", "skills.status", "tools.catalog"]
        _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": .array([.string("operator.admin")])]),
                "features": .object(["methods": .array(methods.map(JSON.string))])])]))
        let signal = gateway.pluginCatalogSignal.revision
        _ = try gateway.receive(.object(["type": .string("event"), "event": .string("plugins.changed"),
            "payload": .object(["generation": .integer(1)])]))
        #expect(gateway.pluginCatalogSignal.revision != signal)
        let service = OpenClawAdministration(gateway: gateway, profile: "default") { active }
        let listing = try C.Item(row(), query: query, agent: nil)
        let reviewed = try await service.discoveryDetail(listing)
        #expect(reviewed.canInstall)
        author = "changed"
        await #expect(throws: WorkspaceClientError.conflict) { try await service.prepareDiscoveryPlugin(reviewed) }
        #expect(writes.isEmpty)
        author = "obsidian"
        let result = try await service.prepareDiscoveryPlugin(reviewed)
        #expect(result.entry.id == "obsidian")
        #expect(result.entry.catalogID == ref && result.entry.enabled && !result.restartRequired)
        #expect(writes.count == 2)
        let after = try await service.discoveryDetail(listing)
        #expect(after.item.installed == true && after.item.enabled == true && after.item.pluginID == "obsidian")
        #expect(!after.canInstall && !after.matchesReview(reviewed))
        #expect(listing.reconciled(with: result.entry)?.status == "Enabled")

        let model = OpenClawDiscoveryModel(service: service, host: "Fixture")
        model.items = [listing]; model.featured = [listing]; model.trending = [listing]; model.official = [listing]
        model.accept(result, listing: listing)
        #expect(model.currentItem(listing).status == "Enabled")
        #expect([model.items, model.featured, model.trending, model.official].allSatisfy { $0.first?.pluginID == "obsidian" })
        await model.loadLocal(force: true)
        #expect(model.localSkills.first?.eligible == true)
        #expect(model.toolGroups.first?.tools.first?.id == "read")
        active = false
        model.items = [listing]
        model.accept(result, listing: listing)
        #expect(model.items.first?.installed == false)
    }
}

extension OpenClawPluginsTests {
    @Test func catalogRefreshSupersedesAnOverlappingReadAndReattachesOnlyTheSameScope() async throws {
        var firstActive = true
        var releaseOldRead: CheckedContinuation<JSON, Never>?
        var firstRead = true
        var writes = 0

        func gateway(scope: String) throws -> OpenClawGateway {
            let gateway = OpenClawGateway(scope: scope) { method, _ in
                switch method {
                case "agents.list": return .object(["defaultId": .string("main"), "agents": .array([.object(["id": .string("main")])])])
                case "plugins.list": return .object(["mutationAllowed": .boolean(true), "generation": .integer(1), "plugins": .array([])])
                case "skills.status":
                    if firstRead {
                        firstRead = false
                        return await withCheckedContinuation { releaseOldRead = $0 }
                    }
                    return .object(["agentId": .string("main"), "skills": .array([.object(["skillKey": .string("fresh"),
                        "name": .string("Fresh"), "eligible": .boolean(true)])])])
                case "tools.catalog":
                    return .object(["agentId": .string("main"), "groups": .array([.object(["id": .string("fresh"), "label": .string("Fresh"),
                        "tools": .array([.object(["id": .string("read")])])])])])
                default: writes += 1; throw WorkspaceClientError.invalidRequest
                }
            }
            let methods = ["agents.list", "sessions.list", "chat.history", "plugins.list", "skills.status", "tools.catalog"]
            _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
                "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                    "auth": .object(["role": .string("operator"), "scopes": .array([.string("operator.admin")])]),
                    "features": .object(["methods": .array(methods.map(JSON.string))])])]))
            return gateway
        }

        let original = try gateway(scope: "same-host")
        let replacement = try gateway(scope: "same-host")
        let foreign = try gateway(scope: "different-host")
        let service = OpenClawAdministration(gateway: original, profile: "default") { firstActive }
        let valid = OpenClawAdministration(gateway: replacement, profile: "default") { true }
        let wrong = OpenClawAdministration(gateway: foreign, profile: "default") { true }
        var offers = 0
        let model = OpenClawDiscoveryModel(service: service, host: "Fixture", reconnect: {
            offers += 1
            return offers == 1 ? wrong : valid
        })
        let old = Task { await model.loadLocal() }
        for _ in 0..<100 where releaseOldRead == nil { try await Task.sleep(for: .milliseconds(10)) }
        let continuation = try #require(releaseOldRead)
        await model.loadLocal(force: true)
        continuation.resume(returning: .object(["agentId": .string("main"), "skills": .array([.object([
            "skillKey": .string("stale"), "name": .string("Stale")])])]))
        await old.value
        #expect(model.localSkills.map(\.id) == ["fresh"])
        #expect(model.toolGroups.map(\.id) == ["fresh"])
        firstActive = false
        #expect(await model.reattach(after: original.connectID))
        #expect(model.service === valid)
        #expect(offers == 2)
        #expect(model.localSkills.first?.id == "fresh" && model.toolGroups.first?.id == "fresh")
        #expect(writes == 0)
    }
}
