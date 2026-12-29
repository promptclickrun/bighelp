import Foundation
import Testing
@testable import Bighelp

/// A bot's Bot Chat on an OpenClaw computer when someone shows, renames, archives or restores it, through the
/// app's own session clients. Hermes keeps "shown in the list" apart from "the bot's chat"; on OpenClaw both
/// come from the chat's group (`category`), which the adapter sets. The Gateway's patch and its rows act as
/// OpenClaw 2026.12.22 did when each step was tried on a real one.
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
                    rows[key] = entry.merging(["key": .string(key), "agentId": .string("main"), "kind": .string("direct"),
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
                case "chat.history": return .object(["messages": .array([])])
                case "sessions.describe": return .object(["session": rows[key].map(JSON.object) ?? .null])
                case "sessions.list":
                    return .object(["sessions": .array(rows.values.map(JSON.object)), "hasMore": .boolean(false), "nextOffset": .null])
                default: throw DirectHermesError.invalidResponse
                }
            }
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

        /// Settings › Chat › Clean up chats.
        func cleanUp() -> DirectHermesSessionMaintenanceClient {
            let owner = host.owner
            return DirectHermesSessionMaintenanceClient(
                rpc: host, http: host, owner: owner, currentOwner: { owner },
                resolveClosableRuntime: { _ in throw HermesSessionMaintenanceError.invalidRequest },
                reconcileClosedRuntime: { _ in })
        }
    }

    /// The bot's Bot Chat, as the first tap on the bot makes it.
    private func botChat(_ chats: Chats) async throws -> (DirectHermesSessionCatalogClient, SessionRecord) {
        let catalog = chats.catalog()
        _ = try await catalog.list()
        let record = try await catalog.createFirstCanonicalChat(profileID: "default").record
        #expect(record.remoteStoredID == "chat-1")
        return (catalog, record)
    }

    /// What a tap on the bot opens, asked by a phone that has just connected.
    private func opens(_ chats: Chats) async throws -> String? {
        let catalog = chats.catalog()
        _ = try await catalog.list()
        guard case .resolved(let chat) = try await catalog.resolveCanonicalChat(profileID: "default") else { return nil }
        return chat.record.remoteStoredID
    }

    @Test func showingABotChatInTheListKeepsItTheBotsChat() async throws {
        let chats = try Chats()
        _ = try await botChat(chats)
        let cleanUp = chats.cleanUp()
        #expect(try await cleanUp.sessions(profileID: "default").map(\.hidden) == [true])
        let shown = try await cleanUp.setHidden(profileID: "default", sessionID: "chat-1", hidden: false)
        #expect(!shown.hidden)
        #expect(try await cleanUp.sessions(profileID: "default").map(\.hidden) == [false])
        #expect(try await opens(chats) == "chat-1")
        #expect(try await chats.catalog().list().map(\.title) == ["Bot Chat"])
        // Asking for the bot's first chat again finds it: nothing takes its place.
        let again = try await chats.scripted.gateway.rpc("session.create", [
            "profile": .string("default"), "title": .string("Bot Chat"), "hidden": .boolean(true)])
        #expect(again.object?["session_id"] == .string("chat-1") && chats.rows.count == 1)
        let hidden = try await cleanUp.setHidden(profileID: "default", sessionID: "chat-1", hidden: true)
        #expect(hidden.hidden)
        #expect(try await opens(chats) == "chat-1")
    }

    @Test func aRenamedBotChatIsAChatOfItsOwnAndTheBotGetsANewOne() async throws {
        let chats = try Chats()
        let (catalog, record) = try await botChat(chats)
        try await catalog.rename(record, title: "Pear notes")
        #expect(chats.row("chat-1")["label"] == .string("Pear notes"))
        #expect(try await opens(chats) == nil)
        let next = try await catalog.createFirstCanonicalChat(profileID: "default").record
        #expect(next.remoteStoredID == "chat-2")
        #expect(try await catalog.list().map(\.title).sorted() == ["Bot Chat", "Pear notes"])
        #expect(try await opens(chats) == "chat-2")
    }

    @Test func anArchivedBotChatWaitsInArchivedChatsAndComesBackAsAChat() async throws {
        let chats = try Chats()
        let (catalog, record) = try await botChat(chats)
        try await catalog.archive(record)
        #expect(chats.row("chat-1")["archived"] == .boolean(true))
        #expect(try await opens(chats) == nil)
        let archived = try await catalog.archivedChats()
        #expect(archived.map(\.storedID) == ["chat-1"])
        let next = try await catalog.createFirstCanonicalChat(profileID: "default").record
        #expect(next.remoteStoredID == "chat-2")
        try await catalog.restoreArchivedChat(try #require(archived.first))
        // Back in the list as an ordinary chat. The bot keeps the one it has now.
        #expect(try await catalog.list().map(\.remoteStoredID).compactMap { $0 }.sorted() == ["chat-1", "chat-2"])
        #expect(try await opens(chats) == "chat-2")
        #expect(try await catalog.archivedChats().isEmpty)
        // A tap on the bot takes the saved chat by its title, the most recently used first. Someone wrote in
        // the restored one, so its title must no longer be the bot's.
        chats.change("chat-1", ["lastActivityAt": .integer(1_798_530_000_000), "updatedAt": .integer(1_798_530_000_000)])
        let records = try await catalog.list()
        #expect(records.filter(\.isBotChat).map(\.remoteStoredID) == ["chat-2"])
        #expect(records.first { $0.remoteStoredID == "chat-1" }?.title
            == SessionRecord.retiredBotChatTitle(at: Date(timeIntervalSince1970: 1_798_530_000)))
    }

    /// Archived and restored in OpenClaw's Control UI, a Bot Chat has nothing on it that says it was retired.
    @Test func aBotChatRestoredElsewhereLeavesTheBotTheOneItHasNow() async throws {
        let chats = try Chats()
        _ = try await botChat(chats)
        chats.change("chat-1", ["archived": .boolean(true)])
        #expect(try await opens(chats) == nil)
        let catalog = chats.catalog()
        _ = try await catalog.list()
        let next = try await catalog.createFirstCanonicalChat(profileID: "default").record
        #expect(next.remoteStoredID == "chat-2")
        chats.change("chat-1", ["archived": .boolean(false), "lastActivityAt": .integer(1_798_530_000_000)])
        #expect(try await opens(chats) == "chat-2")
        #expect(try await catalog.list().filter(\.isBotChat).map(\.remoteStoredID) == ["chat-2"])
        // The bot's own one gone, the other is all it has.
        chats.change("chat-2", ["archived": .boolean(true)])
        #expect(try await opens(chats) == "chat-1")
    }

    /// OpenClaw archives a chat by itself after a month without use. Nobody put it away.
    @Test func aBotNotUsedForAMonthKeepsItsBotChat() async throws {
        let chats = try Chats()
        _ = try await botChat(chats)
        chats.sweep("chat-1")
        #expect(try await opens(chats) == "chat-1")
        #expect(try await chats.catalog().list().filter(\.isBotChat).map(\.remoteStoredID) == ["chat-1"])
        let again = try await chats.scripted.gateway.rpc("session.create", [
            "profile": .string("default"), "title": .string("Bot Chat"), "hidden": .boolean(true)])
        #expect(again.object?["session_id"] == .string("chat-1") && chats.rows.count == 1)
        #expect(try await chats.catalog().archivedChats().isEmpty)
        // The next message brings it back first: the Gateway takes none for an archived chat.
        let sent = try await chats.scripted.gateway.rpc("prompt.submit", [
            "session_id": .string("chat-1"), "text": .string("Hello"), "submission_id": .string(UUID().uuidString.lowercased())])
        #expect(sent.object?["status"] == .string("streaming"))
        #expect(chats.row("chat-1")["archived"] == .boolean(false))
        #expect(chats.scripted.methods.suffix(3) == ["sessions.patch", "sessions.describe", "chat.send"])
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

    @Test func noOtherChatTakesTheBotChatsName() async throws {
        let chats = try Chats()
        let (catalog, record) = try await botChat(chats)
        try await catalog.rename(record, title: "Pear notes")
        let refused = await #expect(throws: WorkspaceClientError.self) { try await catalog.rename(record, title: "Bot Chat") }
        #expect(refused?.errorDescription?.contains("Bot Chat is the name of a bot's own chat") == true)
        #expect(chats.row("chat-1")["label"] == .string("Pear notes"))
        // One named so elsewhere still isn't the bot's.
        chats.change("chat-1", ["label": .string("Bot Chat"), "displayName": .string("Bot Chat")])
        #expect(try await catalog.list().filter(\.isBotChat).isEmpty)
    }

    /// A chat is named after its first message, and those two words are taken.
    @Test func aChatThatBeginsWithThoseWordsGetsANumber() async throws {
        let chats = try Chats()
        let gateway = try #require(chats.scripted.gateway)
        _ = try await gateway.rpc("session.create", ["profile": .string("default")])
        let session = try #require(gateway.sessions.values.first)
        gateway.name(session, after: "Bot Chat")
        for _ in 0..<200 where chats.row("chat-1")["label"] == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(chats.row("chat-1")["label"] == .string("Bot Chat 2"))
        #expect(try await chats.catalog().list().filter(\.isBotChat).isEmpty)
    }
}
