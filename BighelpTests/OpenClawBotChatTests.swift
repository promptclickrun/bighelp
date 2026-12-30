import Foundation
import Testing
@testable import Bighelp

/// The app's session clients against a scripted OpenClaw Gateway. A bot tap belongs
/// to its native Main Chat. Existing private Bot Chats remain separate conversations.
@MainActor
struct OpenClawBotChatTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    /// A Gateway that keeps one bot's chats: `sessions.create`, `patch`, `describe` and `list` over the same rows.
    @MainActor
    private final class Chats {
        let scripted: OpenClawScriptedGateway
        let host: OpenClawAdaptedHost
        private(set) var rows: [String: Object] = [:]
        static let noPin = #"{"code":"INVALID_REQUEST","message":"cannot pin an archived session; restore it first"}"#
        /// A chat whose worktree is gone, with the copy OpenClaw kept of it for 30 days.
        static let copyGone = #"{"code":"UNAVAILABLE","message":"Session worktree snapshot is missing or unavailable. Restore the original repository snapshot, or start a new worktree task. The conversation is preserved.","retryable":true}"#
        static let isArchived = #"{"code":"INVALID_REQUEST","message":"Session \"agent:main:bighelp:bot-chat\" is archived. Restore it before starting new work."}"#

        init() throws {
            scripted = try OpenClawScriptedGateway(methods: ["sessions.create", "sessions.describe", "sessions.patch", "chat.send"])
            host = try OpenClawAdaptedHost(scripted)
            scripted.answer = { [unowned self] method, params in
                let key = params["key"]?.string ?? ""
                switch method {
                case "sessions.create":
                    let id = "chat-\(rows.count + 1)"
                    let made = 1_798_520_916_016 + rows.count * 60_000
                    var entry: Object = ["sessionId": .string(id), "createdVia": .string("operator"), "chatType": .string("direct"),
                                         "createdAt": .integer(made), "updatedAt": .integer(made)]
                    entry["displayName"] = params["displayName"]
                    let agent = try #require(params["agentId"]?.string)
                    let main = key == "agent:\(agent):\(scripted.mainKey)"
                    rows[key] = entry.merging(["key": .string(key), "agentId": .string(agent), "kind": .string("direct"),
                                               "isMain": .boolean(main), "classification": .string(main ? "main" : "direct"),
                                               "archived": .boolean(false), "pinned": .boolean(false),
                                               "hasMessages": .boolean(false)]) { _, new in new }
                    return .object(["ok": .boolean(true), "key": .string(key), "sessionId": .string(id), "entry": .object(entry)])
                case "sessions.patch":
                    guard var row = rows[key], row["sessionId"] == params["expectedSessionId"] else { throw DirectHermesError.invalidResponse }
                    if params["pinned"] == .boolean(true), row["archived"] == .boolean(true) { throw try scripted.refusal(Self.noPin) }
                    if params["archived"] == .boolean(false), row["copyGone"] != nil { throw try scripted.refusal(Self.copyGone) }
                    // Who archived it first stays: archiving an archived chat changes nothing.
                    if params["archived"] == .boolean(false) { row["archiveReason"] = nil }
                    else if params["archived"] == .boolean(true), row["archived"] != .boolean(true) { row["archiveReason"] = .string("manual") }
                    for field in ["category", "archived", "label", "pinned"] {
                        if let value = params[field] { row[field] = value == .null ? nil : value }
                    }
                    // A row names a labelled chat by its label.
                    if let label = row["label"] { row["displayName"] = label }
                    rows[key] = row
                    return .object(["ok": .boolean(true), "key": .string(key), "entry": .object(row)])
                case "chat.send":
                    let key = params["sessionKey"]?.string ?? ""
                    guard let row = rows[key], row["sessionId"] == params["expectedSessionId"] else { throw DirectHermesError.invalidResponse }
                    guard row["archived"] != .boolean(true) else { throw try scripted.refusal(Self.isArchived) }
                    return .object(["runId": params["idempotencyKey"] ?? .null, "status": .string("started")])
                case "chat.history":
                    let key = try #require(params["sessionKey"]?.string)
                    let id = try #require(rows[key]?["sessionId"])
                    return .object(["sessionKey": .string(key), "sessionId": id, "messages": .array([
                        .object(["role": .string("user"), "content": .string("Existing message"),
                                 "__openclaw": .object(["seq": .integer(1)])])])])
                case "sessions.describe": return .object(["session": rows[key].map(JSON.object) ?? .null])
                case "sessions.list":
                    return .object(["sessions": .array(rows.values.map(JSON.object)), "hasMore": .boolean(false), "nextOffset": .null])
                default: throw DirectHermesError.invalidResponse
                }
            }
        }

        func seed(_ key: String, _ id: String, agent: String = "main", fields: Object = [:]) {
            let main = key == "agent:\(agent):\(scripted.mainKey)"
            let row: Object = ["key": .string(key), "sessionId": .string(id), "agentId": .string(agent),
                               "kind": .string("direct"), "isMain": .boolean(main),
                               "classification": .string(main ? "main" : "direct"),
                               "updatedAt": .integer(1_798_520_916_016), "hasMessages": .boolean(true)]
            rows[key] = row.merging(fields) { $1 }
        }

        func row(_ id: String) -> Object { rows.values.first { $0["sessionId"] == .string(id) } ?? [:] }

        /// What another client (OpenClaw's Control UI) changes: the row itself, with none of the app's groups.
        func change(_ id: String, _ fields: Object) {
            guard let key = rows.first(where: { $0.value["sessionId"] == .string(id) })?.key else { return }
            rows[key]?.merge(fields) { _, new in new }
        }

        /// What the Gateway does by itself with a chat nobody used for a month.
        func sweep(_ id: String) {
            change(id, ["archived": .boolean(true), "archivedAt": .integer(1_798_528_150_436), "archiveReason": .string("age-retention"),
                        "hasMessages": .boolean(true)])
        }

        func catalog() -> DirectHermesSessionCatalogClient {
            let owner = host.owner
            let workspace = DirectHermesWorkspaceClient(rpc: host, http: host, owner: owner, capabilities: .init(owner: owner),
                                                        currentOwner: { owner })
            return DirectHermesSessionCatalogClient(workspace: workspace, owner: owner, currentOwner: { owner },
                                                    selectedFolderPath: { _ in nil }, onCreationStateChange: { _ in })
        }
    }

    @Test func anExistingMainKeepsItsMessagesAndMetadataAlongsideEachLegacyChat() async throws {
        let chats = try Chats()
        let gateway = try #require(chats.scripted.gateway)
        let key = "agent:main:main"
        chats.seed(key, "native", fields: ["label": .string("Mailbox"), "category": .string("personal")])
        chats.seed("agent:main:bighelp:bot-chat", "old", fields: ["displayName": .string("Bot Chat"),
            "category": .string("bighelp-hidden"), "updatedAt": .integer(1_798_525_916_016)])
        chats.seed("agent:main:bighelp:bot-chat-1", "second", fields: ["displayName": .string("Bot Chat")])
        chats.seed("agent:main:bighelp:bot-chat-2", "third", fields: ["label": .string("Retained notes"),
            "category": .string("bighelp-retired")])
        chats.seed("agent:main:bighelp:bot-chat-3", "away", fields: ["archived": .boolean(true),
            "archiveReason": .string("manual"), "category": .string("bighelp-hidden")])
        chats.seed("agent:main:bighelp:decoy", "other", fields: ["label": .string("Main Chat")])
        let original = chats.rows
        let catalog = chats.catalog()
        let records = try await catalog.list()
        #expect(records.filter(\.isMainChat).map(\.remoteStoredID) == ["native"])
        #expect(records.filter(\.isBotChat).isEmpty)
        #expect(records.first { $0.remoteStoredID == "old" }?.title == "Bot Chat (legacy)")
        #expect(records.first { $0.remoteStoredID == "second" }?.title == "Bot Chat (legacy 1)")
        #expect(records.first { $0.remoteStoredID == "third" }?.title == "Retained notes")
        #expect(records.first { $0.remoteStoredID == "other" }?.title == "Main Chat")
        let named = try await gateway.rpc("session.list", ["title": .string("Main Chat")])
        #expect(Set(named.object?["sessions"]?.array?.compactMap { $0.object?["id"]?.string } ?? []) == ["native", "other"])
        let current = try await gateway.rpc("session.list", ["openclaw_main": .boolean(true)])
        #expect(current.object?["sessions"]?.array?.compactMap { $0.object?["id"]?.string } == ["native"])
        #expect(try await catalog.archivedChats().map(\.storedID) == ["away"])
        guard case .resolved(let opened) = try await catalog.resolveCanonicalChat(profileID: "default", previouslyKnownID: "old")
        else { Issue.record("Existing Main Chat was not found"); return }
        #expect(opened.record.isMainChat && opened.record.remoteStoredID == "native" && opened.record.title == "Main Chat")
        let history = try await gateway.rpc("session.history", ["session_id": .string("native")])
        #expect(history.object?["count"] == .integer(1))
        #expect(chats.scripted.calls.last?.params["sessionKey"] == .string(key))
        _ = try await gateway.rpc("prompt.submit", ["session_id": .string("native"), "text": .string("Follow up")])
        let sent = try #require(chats.scripted.calls.last { $0.method == "chat.send" })
        #expect(sent.params["sessionKey"] == .string(key) && sent.params["sessionId"] == .string("native"))
        #expect(sent.params["expectedSessionId"] == .string("native"))
        #expect(!chats.scripted.methods.contains("sessions.create") && !chats.scripted.methods.contains("sessions.patch"))
        #expect(chats.rows == original)
        // The old conversation still resolves to its own key and transcript.
        _ = try await gateway.rpc("session.resume", ["profile": .string("default"), "session_id": .string("old")])
        #expect(chats.scripted.calls.last?.params["sessionKey"] == .string("agent:main:bighelp:bot-chat"))
    }

    @Test func firstOpenCreatesOnlyTheSelectedAgentsMainAndReadsItBack() async throws {
        let chats = try Chats()
        chats.scripted.agents = ["studio", "default", "all"].map { .object(["id": .string($0)]) }
        chats.scripted.mainKey = "desk"
        let gateway = try #require(chats.scripted.gateway)
        let catalog = chats.catalog()
        _ = try await catalog.list()
        #expect(chats.rows.isEmpty)
        let main = try await catalog.createFirstCanonicalChat(profileID: "default").record
        #expect(main.isMainChat && !main.isBotChat && main.title == "Main Chat")
        #expect(main.remoteStoredID == "chat-1" && chats.row("chat-1")["key"] == .string("agent:studio:desk"))
        let first = try #require(chats.scripted.calls.firstIndex { $0.method == "sessions.create" })
        let request = chats.scripted.calls[first].params
        #expect(Set(request.keys) == ["key", "agentId", "idempotencyKey"])
        #expect(request["key"] == .string("agent:studio:desk") && request["agentId"] == .string("studio"))
        #expect(chats.scripted.calls[first - 1].method == "sessions.describe")
        #expect(chats.scripted.calls[first + 1].method == "sessions.describe")
        let repeated = try await gateway.rpc("session.create", ["profile": .string("default"), "openclaw_main": .boolean(true)])
        #expect(repeated.object?["stored_session_id"] == .string("chat-1"))
        #expect(repeated.object?["messages_omitted"] == .boolean(true))
        #expect(repeated.object?["info"]?.object?["openclaw_main"] == .boolean(true))
        #expect(chats.scripted.methods.filter { $0 == "sessions.create" }.count == 1)
        for (profile, agent) in [("oc.default", "default"), ("oc.all", "all")] {
            let receipt = try await gateway.rpc("session.create", ["profile": .string(profile), "openclaw_main": .boolean(true)])
            let id = try #require(receipt.object?["stored_session_id"]?.string)
            #expect(chats.row(id)["key"] == .string("agent:\(agent):desk"))
        }
        #expect(chats.rows.count == 3 && !chats.scripted.methods.contains("sessions.patch"))
        let other = try await gateway.rpc("session.create", ["profile": .string("default"), "title": .string("Main Chat")])
        #expect(other.object?["info"]?.object?["openclaw_main"] == .boolean(false))
        #expect(chats.row("chat-4")["key"]?.string?.hasPrefix("agent:studio:bighelp:") == true)
        #expect(gateway.workspace.canonicalSessions["default"] == "chat-1")
    }

    @Test func ambiguousRoutingAndLegacyCreationRequestsNeverWrite() async throws {
        let chats = try Chats()
        let gateway = try #require(chats.scripted.gateway)
        for (scope, suffix) in [("global", "main"), ("per-sender", "bighelp:bot-chat"), ("unknown", "main")] {
            chats.scripted.mainKey = suffix
            chats.scripted.sessionScope = scope
            await #expect(throws: DirectHermesError.self) {
                _ = try await gateway.rpc("session.create", ["profile": .string("default"), "openclaw_main": .boolean(true)])
            }
        }
        for title in ["Bot Chat", "Main Chat"] {
            await #expect(throws: WorkspaceClientError.invalidRequest) {
                _ = try await gateway.rpc("session.create", ["title": .string(title), "hidden": .boolean(true)])
            }
        }
        #expect(chats.scripted.methods.isEmpty && chats.rows.isEmpty)
    }

    @Test func aResetInvalidatesTheOldPhysicalSessionAndProtectsTheNewMain() async throws {
        let chats = try Chats()
        let gateway = try #require(chats.scripted.gateway)
        let key = "agent:main:main"
        chats.seed(key, "first")
        let query: Object = ["profile": .string("default"), "openclaw_main": .boolean(true)]
        _ = try await gateway.rpc("session.list", query)
        #expect(gateway.workspace.canonicalSessions["default"] == "first")
        chats.seed(key, "replacement")
        _ = try await gateway.rpc("session.list", query)
        #expect(gateway.workspace.canonicalSessions["default"] == "replacement")
        #expect(gateway.sessions["first"] == nil)
        await #expect(throws: DirectHermesError.self) {
            _ = try await gateway.rpc("prompt.submit", ["session_id": .string("first"), "text": .string("Stale")])
        }
        _ = try await gateway.rpc("session.resume", ["session_id": .string("replacement"), "omit_messages": .boolean(true)])
        for (method, fields) in [("session.title", ["title": JSON.string("Other")]), ("session.archive", ["archived": .boolean(true)]),
                                 ("session.set_hidden", ["hidden": .boolean(true)]), ("session.delete", [:])] as [(String, Object)] {
            await #expect(throws: DirectHermesError.self) {
                _ = try await gateway.rpc(method, fields.merging(["session_id": .string("replacement")]) { $1 })
            }
        }
        chats.sweep("replacement")
        _ = try await gateway.rpc("session.list", query)
        await #expect(throws: DirectHermesError.self) {
            _ = try await gateway.rpc("prompt.submit", ["session_id": .string("replacement"), "text": .string("Archived")])
        }
        chats.change("replacement", ["agentId": .string("other")])
        await #expect(throws: DirectHermesError.self) { _ = try await gateway.rpc("session.list", query) }
        #expect(gateway.workspace.canonicalSessions["default"] == nil)
        #expect(Set(chats.scripted.methods).isSubset(of: ["sessions.describe", "sessions.list"]))
    }

    @Test func aPreviouslyOrdinaryChatPromotedToMainIsNotEditableFromItsStaleRow() async throws {
        for (method, fields) in [("session.title", ["title": JSON.string("Other")]),
                                 ("session.archive", ["archived": .boolean(true)]),
                                 ("session.set_hidden", ["hidden": .boolean(true)]),
                                 ("session.delete", [:])] as [(String, Object)] {
            let chats = try Chats()
            let gateway = try #require(chats.scripted.gateway)
            chats.seed("agent:main:desk", "ordinary", fields: ["createdVia": .string("operator"), "archived": .boolean(true)])
            let session = try #require(try await gateway.inventory("default").first)
            #expect(!session.canonical && !session.isProtectedMain)
            session.attached = true
            chats.scripted.mainKey = "desk"
            chats.change("ordinary", ["isMain": .boolean(true), "classification": .string("main")])
            await #expect(throws: DirectHermesError.self) {
                _ = try await gateway.rpc(method, fields.merging(["session_id": .string("ordinary")]) { $1 })
            }
            #expect(chats.scripted.methods == ["sessions.list", "sessions.describe"])
            #expect(session.isProtectedMain)
            #expect(!chats.scripted.methods.contains("sessions.patch") && !chats.scripted.methods.contains("sessions.delete"))
        }
    }

    @Test func aChatPromotedToMainHasNoMoveDestinationsFromItsStaleRow() async throws {
        let scripted = try OpenClawScriptedGateway(methods: [
            "projects.list", "projects.moveSession", "projects.moveSessionOptions", "sessions.describe"
        ], scopes: ["operator.admin"])
        let gateway = try #require(scripted.gateway)
        let original: Object = ["agentId": .string("helper"), "key": .string("agent:helper:desk"),
                                "sessionId": .string("ordinary"), "kind": .string("direct"),
                                "createdVia": .string("operator"), "isMain": .boolean(false), "classification": .string("direct")]
        scripted.answer = { method, _ in
            if method == "sessions.list" { return .object(["sessions": .array([.object(original)])]) }
            if method == "sessions.describe" {
                return .object(["session": .object(original.merging(["isMain": .boolean(true), "classification": .string("main")]) { $1 })])
            }
            throw DirectHermesError.invalidResponse
        }
        _ = try await gateway.inventory("helper")
        scripted.mainKey = "desk"
        #expect(try await gateway.moveDestinations(stored: "ordinary", profile: "helper").isEmpty)
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            _ = try await gateway.rpc("session.workspace.move", ["profile": .string("helper"),
                "session_key": .string("ordinary"), "cwd": .string("/srv/fixture")])
        }
        #expect(scripted.methods == ["sessions.list", "sessions.describe"])
    }

    @Test func mainChatCannotBeMovedIntoAProjectEvenByAnAdmin() async throws {
        let scripted = try OpenClawScriptedGateway(methods: [
            "projects.list", "projects.moveSession", "projects.moveSessionOptions", "sessions.describe"
        ], scopes: ["operator.admin"])
        let gateway = try #require(scripted.gateway)
        let main: Object = ["agentId": .string("helper"), "key": .string("agent:helper:main"),
                            "sessionId": .string("native"), "kind": .string("direct"), "isMain": .boolean(true)]
        scripted.answer = { method, _ in
            guard method == "sessions.list" else { throw DirectHermesError.invalidResponse }
            return .object(["sessions": .array([.object(main)])])
        }
        #expect(try await gateway.moveDestinations(stored: "native", profile: "helper").isEmpty)
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            _ = try await gateway.rpc("session.workspace.move", ["profile": .string("helper"),
                "session_key": .string("native"), "cwd": .string("/srv/fixture")])
        }
        #expect(scripted.methods == ["sessions.list"])
    }

    @Test func voiceChecksTheSelectedAgentsConfiguredKeyWithoutMakingAChat() async throws {
        let scripted = try OpenClawScriptedGateway(methods: [
            "chat.send", "sessions.describe", "talk.catalog", "talk.client.create", "talk.client.close"
        ])
        scripted.mainKey = "desk"
        scripted.answer = { method, params in
            #expect(method == "talk.catalog")
            #expect(params["sessionKey"] == .string("agent:helper:desk"))
            return .object(["realtime": .object(["providers": .array([])])])
        }
        #expect(try await scripted.gateway.liveVoiceReadiness(profile: "helper", provider: .apiKey) == .providerMissing)
        #expect(scripted.methods == ["talk.catalog"])
    }

    @Test func creatingOrdinaryChatsDoesNotImplyMainChatReadbackSupport() throws {
        let scripted = try OpenClawScriptedGateway(methods: ["chat.send", "sessions.create"])
        let capabilities = scripted.gateway.manifest.operationAvailability
        #expect(capabilities[.sessionsCreate] == .available)
        #expect(capabilities[.canonicalAgentChat] != .available)
    }

    @Test func anIdleChatStaysInTheListAndCanBePinnedOrPutAway() async throws {
        let chats = try Chats()
        for name in ["Orchard plan", "Pear order"] {
            _ = try await chats.scripted.gateway.rpc("session.create", ["profile": .string("default"), "title": .string(name)])
        }
        for id in ["chat-1", "chat-2"] { chats.sweep(id) }
        let catalog = chats.catalog()
        let records = try await catalog.list()
        #expect(records.map(\.title).sorted() == ["Orchard plan", "Pear order"])
        let found = try await chats.scripted.gateway.http(.init(path: "/api/sessions/search", method: .get, query: [
            .init(name: "profile", value: "default"), .init(name: "q", value: "pear")]))
        #expect(found.object?["results"]?.array?.map { $0.object?["id"] } == [.string("chat-2")])
        #expect(try await catalog.archivedChats().isEmpty)
        try await catalog.setPinned(try #require(records.first { $0.remoteStoredID == "chat-1" }), pinned: true)
        #expect(chats.row("chat-1")["pinned"] == .boolean(true) && chats.row("chat-1")["archived"] == .boolean(false))
        // Put away by the person, it is theirs: it leaves the list for Archived Chats.
        try await catalog.archive(try #require(records.first { $0.remoteStoredID == "chat-2" }))
        #expect(chats.row("chat-2")["archiveReason"] == .string("manual"))
        #expect(try await catalog.archivedChats().map(\.storedID) == ["chat-2"])
        #expect(try await catalog.list().map(\.title) == ["Orchard plan"])
    }

    /// Its worktree went into the archive with it. Deleting the chat is the end of both, and Archived Chats says so.
    @Test func anArchivedChatWithAWorktreeSaysWhatItsDeleteTakes() async throws {
        let chats = try Chats()
        for name in ["Orchard plan", "Pear order"] {
            _ = try await chats.scripted.gateway.rpc("session.create", ["profile": .string("default"), "title": .string(name)])
        }
        let put: Object = ["archived": .boolean(true), "archiveReason": .string("manual")]
        chats.change("chat-1", put)
        chats.change("chat-2", put.merging(["worktreeState": .string("removed-snapshot"), "worktree": .object([
            "id": .string("10b7db4a-fa67-49aa-8762-32761397de05"), "branch": .string("openclaw/pear-work")])]) { $1 })
        let archived = try await chats.catalog().archivedChats()
        let plain = try #require(archived.first { $0.storedID == "chat-1" })
        #expect(plain.deleteWarning?.contains("compressed copy") == true)
        var hermes = plain
        hermes.isOpenClaw = false
        #expect(hermes.deleteWarning == nil)
        let coding = try #require(archived.first { $0.storedID == "chat-2" })
        #expect(coding.deleteWarning?.contains("compressed copy") == true)
        #expect(coding.deleteWarning?.contains("openclaw/pear-work") == true)
        #expect(coding.deleteWarning?.contains("never pushed") == true)
    }

    /// A coding chat is out of use for good once its worktree's copy is gone: OpenClaw never takes it out of the
    /// archive again. The person can still put it away, and take it back out to read.
    @Test func aCodingChatLeftForMonthsCanBePutAwayAndReadAgain() async throws {
        let chats = try Chats()
        _ = try await chats.scripted.gateway.rpc("session.create", ["profile": .string("default"), "title": .string("Pear code")])
        chats.sweep("chat-1")
        chats.change("chat-1", ["copyGone": .boolean(true), "worktreeState": .string("removed-snapshot"), "worktree": .object([
            "id": .string("10b7db4a-fa67-49aa-8762-32761397de05"), "branch": .string("openclaw/pear-work")])])
        let catalog = chats.catalog()
        let record = try #require(try await catalog.list().first)
        let refused = await #expect(throws: DirectHermesError.self) {
            _ = try await chats.scripted.gateway.rpc("prompt.submit", ["session_id": .string("chat-1"), "text": .string("Go on")])
        }
        guard case .rpcRejected(4030, let message) = refused else { Issue.record("not a refusal"); return }
        #expect(message.text == "This chat's worktree was removed, and its changes can't be brought back. Start a new chat to go on with the project")
        #expect(!chats.scripted.methods.contains("chat.send"))
        try await catalog.archive(record)
        #expect(try await catalog.list().isEmpty)
        let away = try #require(try await catalog.archivedChats().first)
        try await catalog.restoreArchivedChat(away)
        #expect(try await catalog.archivedChats().isEmpty)
        #expect(try await catalog.list().map(\.title) == ["Pear code"])
        // So can one that the person archived, long enough ago.
        chats.change("chat-1", ["archiveReason": .string("manual"), "category": .null])
        let own = try #require(try await catalog.archivedChats().first)
        try await catalog.restoreArchivedChat(own)
        #expect(try await catalog.list().map(\.title) == ["Pear code"])
        #expect(chats.row("chat-1")["archived"] == .boolean(true))
    }

    /// On Hermes these leave the chat as it is. OpenClaw takes them, from a pairing that manages it, for "empty
    /// this chat": what was said is gone from it, and no screen of the app shows it again.
    @Test func aCommandThatEmptiesTheChatIsNeverSent() async throws {
        let chats = try Chats()
        let gateway = try #require(chats.scripted.gateway)
        _ = try await gateway.rpc("session.create", ["profile": .string("default")])
        func send(_ method: String, _ fields: Object) async throws -> JSON {
            try await gateway.rpc(method, fields.merging(["session_id": .string("chat-1")]) { $1 })
        }
        for (method, fields) in [("slash.exec", ["command": JSON.string("/new")]), ("prompt.submit", ["text": .string(" /Reset now")]),
                                 ("command.dispatch", ["name": .string("new"), "arg": .string("gpt")])] as [(String, Object)] {
            let refused = await #expect(throws: DirectHermesError.self) { _ = try await send(method, fields) }
            guard case .rpcRejected(4030, let message) = refused else { Issue.record("not a refusal"); continue }
            #expect(message.text?.hasSuffix("empties this chat on OpenClaw, and nothing here brings it back. Start another one with New chat") == true)
        }
        #expect(!chats.scripted.methods.contains("chat.send"))
        _ = try await send("prompt.submit", ["text": .string("/newsletter draft")])
        #expect(chats.scripted.methods.last == "chat.send")
    }

    /// A chat is named after its first message, and those two words are taken.
    @Test func aChatThatBeginsWithThoseWordsGetsANumber() async throws {
        let chats = try Chats()
        let gateway = try #require(chats.scripted.gateway)
        _ = try await gateway.rpc("session.create", ["profile": .string("default")])
        let session = try #require(gateway.sessions.values.first)
        gateway.name(session, after: "Main Chat")
        for _ in 0..<200 where chats.row("chat-1")["label"] == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(chats.row("chat-1")["label"] == .string("Main Chat 2"))
        #expect(try await chats.catalog().list().filter(\.isMainChat).isEmpty)
    }
}
