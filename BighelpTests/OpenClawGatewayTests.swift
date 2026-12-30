import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawGatewayTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    private func connection() throws -> DirectHermesSavedConnection {
        let raw = OpenClawHandshake.newKey()
        var saved = DirectHermesSavedConnection(endpoint: try DirectHermesEndpoint(address: "https://gateway.example/prefix"),
            authentication: .bearer(accessToken: "sample-gateway-token", refreshToken: nil, expiresAt: nil),
            provider: "openclaw", userID: try OpenClawHandshake.deviceID(raw))
        saved.openClawDeviceKey = raw
        return saved
    }

    @Test func savedHermesConnectionsDoNotChangeTransport() throws {
        let old = DirectHermesSavedConnection(endpoint: try DirectHermesEndpoint(address: "https://host.example"),
            authentication: .bearer(accessToken: "sample-hermes-token", refreshToken: "refresh", expiresAt: nil),
            provider: "openclaw", userID: "user")
        let bytes = try JSONEncoder().encode(old)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("openClawDeviceKey"))
        let restored = try JSONDecoder().decode(DirectHermesSavedConnection.self, from: bytes)
        try restored.validate()
        #expect(restored == old)
        #expect(!restored.isOpenClaw)
        var other = try connection()
        let encoded = try JSONEncoder().encode(other)
        #expect(try JSONDecoder().decode(DirectHermesSavedConnection.self, from: encoded) == other)
        try other.validate()
        #if DEBUG
        for saved in [restored, other] {
            let transport = DirectHermesClient.withoutSocketForTesting(saved, vault: MemoryVault(saved))
            let owner = WorkspaceOwner(authority: try #require(saved.workspaceAuthority),
                                       authenticationGeneration: UUID(), connectionGeneration: UUID())
            let lease = try DirectHermesOwnedRPC(base: transport, owner: owner, currentOwner: { owner })
            let workspace = DirectHermesWorkspaceClient(rpc: lease, http: lease, owner: owner,
                                                        capabilities: .init(owner: owner), currentOwner: { owner })
            #expect(lease.usesOpenClaw == saved.isOpenClaw)
            #expect(workspace.usesOpenClaw == saved.isOpenClaw)
        }
        #endif
        other.openClawDeviceKey = OpenClawHandshake.newKey()
        #expect(throws: DirectHermesError.savedConnectionInvalid) { try other.validate() }
    }

    @Test func challengeUsesThePairedDeviceAndGrantsAreExplicit() throws {
        var saved = try connection()
        func requests(_ saved: DirectHermesSavedConnection, nonce: String) throws -> Object {
            let frame: JSON = .object(["type": .string("event"), "event": .string("connect.challenge"),
                "payload": .object(["nonce": .string(nonce), "ts": .integer(1_800_000_000_000)])])
            let raw = try OpenClawHandshake.connect(frame, saved: saved, id: "request")
            let connect = try JSONDecoder().decode(JSON.self, from: Data(raw.utf8))
            #expect(connect.object?["method"] == .string("connect"))
            return try #require(connect.object?["params"]?.object)
        }
        let params = try requests(saved, nonce: "first")
        let device = try #require(params["device"]?.object)
        #expect(device["id"]?.string == saved.userID)
        #expect(params["scopes"]?.array?.contains(.string("operator.admin")) == false)
        #expect(try requests(saved, nonce: "second")["device"]?.object?["signature"] != device["signature"])
        #expect(throws: DirectHermesError.invalidResponse) { try requests(saved, nonce: "bad|nonce") }
        saved.openClawAdmin = true
        #expect(try requests(saved, nonce: "third")["scopes"]?.array?.contains(.string("operator.admin")) == true)
    }

    private func gateway(scopes: [String] = ["operator.read", "operator.write"],
                         call: @escaping OpenClawWorkspace.Call = { _, _ in throw DirectHermesError.invalidResponse })
    throws -> OpenClawGateway {
        let gateway = OpenClawGateway(scope: "fixture", call: call)
        let methods = ["agents.list", "sessions.list", "sessions.create", "sessions.describe", "chat.history",
                       "chat.send", "chat.abort", "cron.list", "cron.get", "cron.add", "cron.update", "cron.remove", "agents.files.set",
                       "config.get", "models.authStatus", "commands.list", "sessions.patch", "sessions.search",
                       "talk.catalog", "talk.client.create", "talk.client.close"]
        let result = try gateway.receive(.object([
            "type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": .array(scopes.map(JSON.string))]),
                "features": .object(["methods": .array(methods.map(JSON.string))])])]))
        #expect(result.count == 1)
        return gateway
    }

    @Test func modelCatalogRevisionInvalidatesOnlyThisGatewayOnModelMetadataChanges() throws {
        let connected = try gateway()
        let other = try gateway()
        let initial = connected.modelCatalogRevision
        let otherRevision = other.modelCatalogRevision
        _ = try connected.receive(.object(["type": .string("event"), "event": .string("chat.metadata.changed"),
            "payload": .object(["modelCatalogChanged": .boolean(false)])]))
        #expect(connected.modelCatalogRevision == initial)
        _ = try connected.receive(.object(["type": .string("event"), "event": .string("chat.metadata.changed"),
            "payload": .object(["modelCatalogChanged": .boolean(true)])]))
        #expect(connected.modelCatalogRevision != initial)
        #expect(other.modelCatalogRevision == otherRevision)
        #expect(OpenClawGateway.secondsToAnswer("wizard.next") == 910)
        #expect(OpenClawGateway.expiresAlone("wizard.next"))
    }

    @Test func readsNeverEnableWritesOrExtras() async throws {
        let reader = try gateway(scopes: ["operator.read"])
        let availability = reader.manifest.operationAvailability
        #expect(availability[.schedulesRead] == .available)
        #expect(availability[.watchCompanion] != .available)
        #expect(availability[.dashboardRead] == .available)
        #expect(availability[.dashboardEdit] == .available)
        for key in [WorkspaceCapability.chatSend, .schedulesEdit, .profilesClone, .phoneTools, .agentBoard] {
            #expect(availability[key] != .available)
        }
        let common = try gateway()
        #expect(common.manifest.operationAvailability[.chatSend] == .available)
        #expect(common.manifest.operationAvailability[.watchCompanion] == .available)
        #expect(common.manifest.operationAvailability[.schedulesEdit] != .available)
        let admin = try gateway(scopes: ["operator.admin"])
        #expect(admin.manifest.operationAvailability[.schedulesEdit] == .available)
        await #expect(throws: DirectHermesError.rpcRejected(code: -32601)) {
            try await common.rpc("gateway.restart", [:])
        }
    }

    @Test func providerAndHookInventoriesNeverReturnSecretsOrEnableWrites() async throws {
        var calls: [String] = []
        let gateway = try gateway(scopes: ["operator.read"]) { method, params in
            calls.append(method)
            switch method {
            case "agents.list":
                return .object(["defaultId": .string("main"), "agents": .array([
                    .object(["id": .string("main")]), .object(["id": .string("research")])])])
            case "models.authStatus":
                #expect(params == ["agentId": .string("research")])
                return .object(["providers": .array([.object(["provider": .string("local-ai"),
                    "status": .string("static"), "apiKey": .object(["source": .string("hidden")]),
                    "profiles": .array([.string("hidden")])])])])
            case "config.get":
                return .object(["raw": .string("hidden"), "config": .object(["hooks": .object([
                    "enabled": .boolean(true), "token": .string("hidden"),
                    "mappings": .array([.object(["id": .string("issue"), "action": .string("wake"),
                        "messageTemplate": .string("hidden"), "match": .object(["path": .string("hidden")])])])
                ])])])
            default: throw DirectHermesError.invalidResponse
            }
        }
        let grants = gateway.manifest.operationAvailability
        #expect(grants[.keysRead] == .available && grants[.webhooksRead] == .available)
        #expect(grants[.keysEdit] != .available && grants[.webhooksEdit] != .available)
        let profile = [URLQueryItem(name: "profile", value: "research")]
        let status = try await gateway.http(.init(path: "/api/env", method: .get, query: profile))
        #expect(status == .object(["local-ai": .string("static")]))
        let hooks = try await gateway.http(.init(path: "/api/webhooks", method: .get))
        #expect(hooks.object?["subscriptions"]?.array?.count == 3)
        #expect(hooks.object?["subscriptions"]?.array?.last?.object?["secret_set"] == .boolean(true))
        let data = try JSONEncoder().encode(hooks)
        #expect(!String(decoding: data, as: UTF8.self).contains("hidden"))
        await #expect(throws: DirectHermesError.rpcRejected(code: -32601)) {
            try await gateway.http(.init(path: "/api/webhooks/issue/enabled", method: .put))
        }
        #expect(calls == ["agents.list", "models.authStatus", "config.get"])
    }

    private let key = "agent:main:bighelp:test"

    private func attach(_ gateway: OpenClawGateway) throws -> OpenClawSession {
        // A chat with a name: one without is given one after its first message (`OpenClawChatKeepsTests`).
        let row: Object = ["key": .string(key), "sessionId": .string("a"), "updatedAt": .integer(1_800_000_000_000),
                           "displayName": .string("Test chat")]
        let session = try gateway.remember(row, profile: "default")
        session.attached = true
        return session
    }

    @Test func globalEpochAndReplayMatchTheChatCatalog() async throws {
        let gateway = try gateway()
        let session = try attach(gateway)
        session.own("run")
        let empty = try await gateway.rpc("session.events.since", ["session_id": .string("")])
        #expect(empty.object?["count"] == .integer(0))
        #expect(empty.object?["truncated"] == .boolean(false))
        #expect(empty.object?["open_requests"] == .array([]))
        func frame(_ state: String, _ text: String, _ seq: Int) -> JSON {
            .object(["type": .string("event"), "event": .string("chat"), "seq": .integer(seq),
                "payload": .object(["sessionKey": .string(key), "runId": .string("run"), "state": .string(state),
                                    "message": .object(["content": .string(text)])])])
        }
        _ = try gateway.receive(frame("delta", "Good", 1))
        _ = try gateway.receive(frame("delta", "Good morning", 2))
        _ = try gateway.receive(frame("final", "Good morning", 3))
        let replay = try await gateway.rpc("session.events.since", ["session_id": .string("a"), "last_seen": .integer(0)])
        let events = try #require(replay.object?["events"]?.array)
        #expect(replay.object?["count"]?.integer == events.count)
        #expect(replay.object?["epoch"] == empty.object?["epoch"])
        #expect(events.compactMap { $0.object?["type"]?.string } ==
            ["message.start", "message.delta", "message.delta", "message.complete", "session.info"])
        #expect(events[2].object?["payload"]?.object?["text"] == .string(" morning"))
        #expect(events.last?.object?["payload"]?.object?["profile_name"] == .string("default"))
        #expect(!session.running)
        #expect(throws: DirectHermesError.disconnected(outcomeUnknown: true)) {
            try gateway.receive(frame("delta", "gap", 5))
        }
        for _ in 1...520 { _ = session.event("message.start") }
        #expect(session.replay([:], epoch: "socket").object?["truncated"] == .boolean(true))
        #expect(session.events.count == 512)
    }

    @Test func attachmentAndStopBelongToTheSameTurn() async throws {
        let submission = UUID()
        var writes = [String]()
        let gateway = try gateway { method, input in
            writes.append(method)
            #expect(input["sessionId"] == .string("a"))
            if method == "chat.send" {
                #expect(input["idempotencyKey"]?.string == submission.uuidString.lowercased())
                #expect(input["expectedSessionId"] == .string("a"))
                #expect(input["attachments"]?.array?.first?.object?["fileName"] == .string("test.txt"))
                #expect(input["message"] == .string("Read"))
                return .object(["status": .string("started"), "runId": .string("run")])
            }
            #expect(input["runId"] == .string("run"))
            return .object(["aborted": .boolean(true)])
        }
        let session = try attach(gateway)
        let file = try await OpenClawAttachment.$currentSubmission.withValue(submission) {
            try await session.stage("file.attach", ["name": .string("test.txt"),
                "data_url": .string("data:text/plain;base64,SGk=")])
        }
        let reference = try #require(file.object?["ref_text"]?.string)
        _ = try await gateway.rpc("prompt.submit", ["session_id": .string("a"), "text": .string("Read" + reference),
            "submission_id": .string(submission.uuidString.lowercased())])
        #expect(session.staged.isEmpty)
        _ = try await gateway.rpc("session.interrupt", ["session_id": .string("a")])
        #expect(writes == ["chat.send", "chat.abort"])
        await #expect(throws: (any Error).self) {
            try await gateway.rpc("session.interrupt", ["session_id": .string("a"), "profile": .string("other")])
        }
        #expect(writes.count == 2)
    }

    @Test func aChangedSessionCannotReceiveAnotherChatsHistory() async throws {
        let gateway = try gateway { method, input in
            #expect(method == "chat.history")
            #expect(input["sessionId"] == nil)
            return .object(["sessionKey": input["sessionKey"] ?? .null, "sessionId": .string("replacement"),
                            "messages": .array([])])
        }
        let session = try attach(gateway)
        await #expect(throws: DirectHermesError.invalidResponse) { try await gateway.history(session) }
        _ = try gateway.remember(["key": .string(key), "sessionId": .string("replacement")], profile: "default")
        #expect(gateway.sessions["a"] == nil)
    }

    @Test func coreFileWritesRequireTheWorkspaceAndRevisionReadByTheEditor() async throws {
        var writes = 0
        let gateway = try gateway(scopes: ["operator.admin"]) { method, p in
            switch method {
            case "agents.list":
                return .object(["defaultId": .string("main"), "agents": .array([.object(["id": .string("main")])])])
            case "agents.files.get":
                return .object(["agentId": .string("main"), "workspace": .string("/bot"),
                    "file": .object(["name": .string("USER.md"), "content": .string("old"), "hash": .string("v1"),
                                     "missing": .boolean(false)])])
            case "agents.files.set":
                writes += 1
                #expect(p["expectedWorkspace"] == .string("/bot"))
                #expect(p["expectedHash"] == .string("v1"))
                return .object(["ok": .boolean(true), "agentId": .string("main"),
                                "file": .object(["name": .string("USER.md"), "hash": .string("v2")])])
            default: throw DirectHermesError.invalidResponse
            }
        }
        let input: Object = ["profile": .string("default"), "kind": .string("user"),
                             "text": .string("new"), "expectedSha256": .string("v1")]
        _ = try await gateway.coreFiles("read", input)
        _ = try await gateway.coreFiles("write", input)
        await #expect(throws: WorkspaceClientError.conflict) { try await gateway.coreFiles("write", input) }
        #expect(writes == 1)
    }
}

extension OpenClawGatewayTests {
    @Test func transcriptSearchRespectsVisibilityAndSessionReset() async throws {
        let key = "agent:main:bighelp:one"
        let main = "agent:main:desk"
        let gateway = try gateway { method, fields in
            switch method {
            case "agents.list":
                return .object(["defaultId": .string("main"), "scope": .string("per-sender"), "mainKey": .string("desk"),
                                "agents": .array([.object(["id": .string("main")])])])
            case "sessions.list":
                func row(_ key: String, _ id: String) -> JSON {
                    .object(["sessionId": .string(id), "key": .string(key),
                             "isMain": .boolean(key == main),
                             "kind": .string("direct"), "agentId": .string("main")])
                }
                return .object(["sessions": .array([row(key, "one"), row("agent:main:bighelp:bot-chat", "two"),
                                                    row("agent:main:bighelp-room:abc", "three"), row(main, "native")])])
            case "sessions.search":
                #expect(Set(fields["sessionKeys"]?.array?.compactMap(\.string) ?? []) == [key, "agent:main:bighelp:bot-chat", main])
                #expect(fields["query"] == .string("older"))
                #expect(fields["limit"] == .integer(25))
                return .object(["results": .array([
                    .object(["sessionKey": .string(key), "sessionId": .string("old"), "snippet": .string("wrong")]),
                    .object(["sessionKey": .string(main), "sessionId": .string("two"), "snippet": .string("wrong")]),
                    .object(["sessionKey": .string(main), "sessionId": .string("native"), "snippet": .string("older reply")]),
                    .object(["sessionKey": .string(key), "sessionId": .string("one"), "snippet": .string("older turn")])
                ])])
            default: throw DirectHermesError.invalidResponse
            }
        }
        let response = try await gateway.http(.init(path: "/api/sessions/search", method: .get,
                                                   query: [.init(name: "q", value: "older")]))
        let rows = try #require(response.object?["results"]?.array)
        #expect(rows.count == 2)
        let hit = try #require(rows.first { $0.object?["openclaw_main"] == .boolean(true) }?.object)
        #expect(hit["id"] == .string("native") && hit["snippet"] == .string("older reply"))
        #expect(rows.contains { $0.object?["snippet"] == .string("older turn") })
    }

    @Test func unverifiedMainChatCannotCreateOrAttachAReplacement() async throws {
        let key = "agent:studio:main"
        let input: Object = ["profile": .string("default"), "openclaw_main": .boolean(true)]
        let mismatches: [Object] = [["key": .string("agent:studio:bighelp:bot-chat")], ["agentId": .string("other")],
                         ["kind": .string("group")], ["sessionId": .string("replaced")],
                         ["isMain": .boolean(false)], ["isDock": .boolean(true)], ["isBackground": .boolean(true)]]
        for mismatch in mismatches {
            var creates = 0
            let client = try gateway { method, fields in
                switch method {
                case "agents.list":
                    return .object(["defaultId": .string("studio"), "mainKey": .string("main"), "scope": .string("per-sender"),
                                    "agents": .array([.object(["id": .string("studio")])])])
                case "sessions.describe":
                    #expect(fields["key"] == .string(key))
                    if creates == 0 { return .object(["session": .null]) }
                    let row: Object = ["key": .string(key), "agentId": .string("studio"), "isMain": .boolean(true),
                                       "kind": .string("direct"), "sessionId": .string("native")]
                    return .object(["session": .object(row.merging(mismatch) { $1 })])
                case "sessions.create":
                    creates += 1
                    #expect(fields["key"] == .string(key))
                    return .object(["ok": .boolean(true), "key": .string(key), "sessionId": .string("native"),
                                    "entry": .object(["sessionId": .string("native")])])
                default: Issue.record("Unexpected write or fallback"); throw DirectHermesError.invalidResponse
                }
            }
            await #expect(throws: DirectHermesError.invalidResponse) { _ = try await client.rpc("session.create", input) }
            #expect(creates == 1)
            #expect(client.sessions.isEmpty && client.workspace.canonicalSessions.isEmpty)
        }
    }

    @Test func slashCatalogUsesTextAliasesAndOmitsNativeOnlyCommands() async throws {
        let client = try gateway { method, _ in
            #expect(method == "commands.list")
            return .object(["commands": .array([
                .object(["name": .string("help"), "textAliases": .array([.string("/help"), .string("/h"), .string("/H")])]),
                .object(["name": .string("new"), "scope": .string("both"), "textAliases": .array([.string("/new")])]),
                .object(["name": .string("reset"), "scope": .string("both"), "textAliases": .array([.string("/reset")])]),
                .object(["name": .string("internal"), "scope": .string("native")])])])
        }
        let catalog = try await client.rpc("commands.catalog", [:])
        // And Hermes' /plan, which the adapter answers itself. Never the two that wipe the chat (`turn`).
        #expect(catalog.object?["pairs"]?.array?.compactMap { $0.array?.first?.string } == ["/help", "/h", "/plan"])
        let reader = try gateway(scopes: ["operator.read"]) { _, _ in .object(["commands": .array([])]) }
        #expect(try await reader.rpc("commands.catalog", [:]).object?["pairs"] == .array([]))
    }
}

extension OpenClawGatewayTests {
    @Test func talkUsesWriteGrantAndBindsTranscriptEventsToOneCall() async throws {
        let unpaired = try gateway(scopes: ["operator.read"])
        #expect(!unpaired.supportsTalk)
        let key = "agent:main:bighelp:bot-chat"
        let row: Object = ["key": .string(key), "sessionId": .string("stored"), "agentId": .string("main")]
        var closed = 0
        var offered = 0
        let client = try gateway(scopes: ["operator.read", "operator.write"]) { method, params in
            switch method {
            case "sessions.describe": return .object(["session": .object(row)])
            case "talk.client.create":
                #expect(params["model"] == .string("gpt-live-1.1-codex"))
                #expect(params["provider"] == .string("openai"))
                #expect(params["voice"] == .string("cove"))
                #expect(params["transport"] == .string("webrtc"))
                #expect(params["sessionKey"] == .string(key))
                #expect(params["capabilities"]?.array?.contains(.string("gateway-control-v1")) == true)
                return .object(["clientControl": .object(["owner": .string("gateway")]),
                    "transport": .string("webrtc"), "provider": .string("openai"), "model": params["model"] ?? .null,
                    "voiceSessionId": .string("remote"), "clientSecret": .string("single-use-fixture"),
                    "offerUrl": .string(closed > 0 ? "https://elsewhere.invalid/" : "/plugins/openai/realtime/calls")])
            case "talk.client.close":
                #expect(params["voiceSessionId"] == .string("remote"))
                closed += 1
                return .object(["ok": .boolean(true)])
            default: throw DirectHermesError.invalidResponse
            }
        }
        client.exchangeTalkOffer = { ticket, offer in
            offered += 1
            #expect(ticket == "single-use-fixture")
            #expect(offer == "audio")
            return "answer"
        }
        let session = try client.remember(row, profile: "default")
        session.attached = true
        let fields: Object = ["agentId": .string("default"), "sessionId": .string("stored"),
                              "voiceId": .string("local"), "voice": .string("cove"),
                              "provider": .string("codex_subscription"), "sdp": .string("audio"), "after": .integer(0)]
        let response = try await client.talk("native.voice.offer", fields)
        #expect(response["sdp"] == .string("answer"))
        #expect(response["clientSecret"] == nil)
        for id in ["another", "remote"] {
            let caption: JSON = .object(["type": .string("output.text.done"), "payload": .object(["text": .string(id)])])
            _ = try client.receive(.object(["type": .string("event"), "event": .string("talk.event"),
                "payload": .object(["voiceSessionId": .string(id), "talkEvent": caption])]))
        }
        let page = try await client.talk("native.voice.poll", fields)
        #expect(page["next"] == .integer(1))
        #expect(page["events"]?.array?.first?.object?["event"]?.object?["text"] == .string("remote"))
        _ = try await client.talk("native.voice.close", fields)
        #expect(closed == 1)
        await #expect(throws: WorkspaceClientError.invalidResponse) {
            try await client.talk("native.voice.offer", fields)
        }
        #expect(offered == 1)
        #expect(closed == 2)
        #expect(client.talks.isEmpty)
    }
}

/// A reset on another device keeps a chat's routing key and gives it a new conversation. OpenClaw 2026.12's
/// chat, tool and question events name the key and the run, never the conversation.
@MainActor
struct OpenClawSessionResetTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]
    private let key = "agent:main:bighelp:test"

    /// A Gateway whose key leads to `current`. `sessions.describe` waits while `holdsAnswers` is on.
    @MainActor
    private final class Host {
        var current = "a"
        var describes = 0
        var fails = false
        var holdsAnswers = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        var published: [DirectHermesWire.Message] = []

        func answer(_ method: String, _ input: Object) async throws -> JSON {
            switch method {
            case "sessions.describe":
                describes += 1
                if holdsAnswers { await withCheckedContinuation { waiting.append($0) } }
                if fails { throw DirectHermesError.timedOut(outcomeUnknown: false) }
                return .object(["session": .object(["key": input["key"] ?? .null, "sessionId": .string(current)])])
            case "chat.send":
                return .object(["status": .string("started"), "runId": .string("mine")])
            default: throw DirectHermesError.invalidResponse
            }
        }

        func release() {
            holdsAnswers = false
            let ready = waiting
            waiting = []
            ready.forEach { $0.resume() }
        }

        var events: [DirectHermesEvent] {
            published.compactMap { if case .event(let event) = $0 { event } else { nil } }
        }
        var requests: [DirectHermesServerRequest] {
            published.compactMap { if case .request(let request) = $0 { request } else { nil } }
        }
        var text: String {
            events.filter { $0.type == "message.delta" }.compactMap { $0.payload["text"]?.string }.joined()
        }
    }

    private func open(_ host: Host) throws -> (gateway: OpenClawGateway, session: OpenClawSession) {
        let gateway = OpenClawGateway(scope: "fixture") { method, input in try await host.answer(method, input) }
        gateway.publish = { host.published += $0 }
        _ = try gateway.receive(.object([
            "type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"),
                                 "scopes": .array([.string("operator.read"), .string("operator.write")])]),
                "features": .object(["methods": .array(["agents.list", "sessions.list", "sessions.describe",
                                                        "chat.history", "chat.send"].map(JSON.string))])])]))
        let session = try gateway.remember(["key": .string(key), "sessionId": .string("a")], profile: "default")
        session.attached = true
        return (gateway, session)
    }

    private func deliver(_ gateway: OpenClawGateway, _ host: Host, _ name: String, _ payload: Object) throws {
        host.published += try gateway.receive(.object(["type": .string("event"), "event": .string(name),
                                                       "payload": .object(payload)]))
    }

    private func chat(_ run: String, _ state: String, _ text: String) -> Object {
        ["sessionKey": .string(key), "runId": .string(run), "state": .string(state),
         "message": .object(["content": .string(text)])]
    }

    private func tool(_ run: String) -> Object {
        ["sessionKey": .string(key), "runId": .string(run), "stream": .string("tool"),
         "data": .object(["toolCallId": .string("call"), "phase": .string("start"), "name": .string("exec")])]
    }

    private var expires: JSON { .integer(Int(Date.now.timeIntervalSince1970 * 1_000) + 60_000) }

    private func approval(_ id: String) -> Object {
        ["id": .string(id), "approvalKind": .string("exec"), "expiresAtMs": expires,
         "request": .object(["command": .string("echo Bighelp"), "sessionKey": .string(key),
                             "allowedDecisions": .array([.string("allow-once"), .string("deny")])])]
    }

    private func question(_ id: String) -> Object {
        ["id": .string(id), "sessionKey": .string(key), "status": .string("pending"), "expiresAtMs": expires,
         "questions": .array([.object(["questionId": .string("city"), "question": .string("Which city?"),
                                       "options": .array([.object(["label": .string("Rome")])])])])]
    }

    private func settle(_ done: () -> Bool = { false }) async {
        for _ in 0..<200 where !done() { await Task.yield() }
    }

    @Test func aResetOnAnotherDeviceNeverStreamsIntoTheOldChat() async throws {
        let host = Host()
        let (gateway, _) = try open(host)
        host.current = "b"
        try deliver(gateway, host, "chat", chat("theirs", "delta", "New conversation"))
        try deliver(gateway, host, "agent", tool("theirs"))
        try deliver(gateway, host, "chat", chat("theirs", "final", "New conversation"))
        await settle()
        #expect(host.published.isEmpty)
        #expect(gateway.sessions["a"] == nil)
        // The answer covers everything else that arrives for the key.
        try deliver(gateway, host, "chat", chat("next", "delta", "More"))
        await settle()
        #expect(host.published.isEmpty)
        #expect(host.describes == 1)
    }

    @Test func aResetOnAnotherDeviceNeverAsksInTheOldChat() async throws {
        for (event, payload) in [("exec.approval.requested", approval("one")), ("question.requested", question("one"))] {
            let host = Host()
            let (gateway, _) = try open(host)
            host.current = "b"
            try deliver(gateway, host, event, payload)
            await settle()
            #expect(host.requests.isEmpty)
        }
    }

    @Test func anotherDevicesRunInTheSameConversationKeepsItsOrder() async throws {
        let host = Host()
        host.holdsAnswers = true
        let (gateway, session) = try open(host)
        try deliver(gateway, host, "chat", chat("theirs", "delta", "Good"))
        try deliver(gateway, host, "agent", tool("theirs"))
        await settle { host.describes == 1 }
        #expect(host.published.isEmpty)
        // Learning of the run some other way doesn't let a later event overtake the held ones.
        session.row["activeRunIds"] = .array([.string("theirs")])
        try deliver(gateway, host, "chat", chat("theirs", "delta", "Good morning"))
        #expect(host.published.isEmpty)
        host.release()
        await settle { !host.published.isEmpty }
        #expect(host.events.map(\.type) == ["message.start", "message.delta", "tool.start", "message.delta"])
        try deliver(gateway, host, "chat", chat("theirs", "final", "Good morning"))
        #expect(host.text == "Good morning")
        #expect(host.events.last?.type == "session.info")
        #expect(!session.running)
        #expect(host.describes == 1)
    }

    @Test func aRunThisAppStartedStreamsAtOnce() async throws {
        let host = Host()
        let (gateway, _) = try open(host)
        _ = try await gateway.rpc("prompt.submit", ["session_id": .string("a"), "text": .string("Hi")])
        try deliver(gateway, host, "chat", chat("mine", "delta", "Hello"))
        #expect(host.text == "Hello")
        #expect(host.describes == 0)
    }

    @Test func eventsWaitWhenTheGatewayDoesNotAnswer() async throws {
        let host = Host()
        host.fails = true
        let (gateway, session) = try open(host)
        try deliver(gateway, host, "chat", chat("theirs", "delta", "Good"))
        await settle { host.describes == 1 && session.checkingRuns.isEmpty }
        #expect(host.published.isEmpty)
        #expect(gateway.sessions["a"] === session)
        host.fails = false
        try deliver(gateway, host, "chat", chat("theirs", "delta", "Good morning"))
        await settle { host.text == "Good morning" }
        #expect(host.text == "Good morning")
    }

    @Test func aPromptWithdrawnBeforeItsCheckNeverShows() async throws {
        let host = Host()
        host.holdsAnswers = true
        let (gateway, _) = try open(host)
        try deliver(gateway, host, "exec.approval.requested", approval("gone"))
        try deliver(gateway, host, "exec.approval.requested", approval("kept"))
        await settle { host.describes == 2 }
        try deliver(gateway, host, "exec.approval.resolved", ["id": .string("gone")])
        host.release()
        await settle { !host.requests.isEmpty }
        #expect(host.requests.map { $0.params["request_id"] } == [.string("kept")])
    }

    @Test func aResetEndsTheOldChatsPrompts() async throws {
        let host = Host()
        let (gateway, _) = try open(host)
        try deliver(gateway, host, "exec.approval.requested", approval("one"))
        await settle { !host.requests.isEmpty }
        let shown = try #require(host.requests.first)
        _ = try gateway.remember(["key": .string(key), "sessionId": .string("b")], profile: "default")
        #expect(host.events.last?.type == "request.cancel")
        #expect(host.events.last?.payload["id"] == .string(shown.id))
        #expect(gateway.prompts.openRequests("a").isEmpty)
    }
}
