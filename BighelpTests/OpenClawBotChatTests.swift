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

        init() throws {
            scripted = try OpenClawScriptedGateway(methods: ["sessions.create", "sessions.describe", "sessions.patch", "chat.send"])
            host = try OpenClawAdaptedHost(scripted)
            scripted.answer = { [unowned self] method, params in
                let key = params["key"]?.string ?? ""
                switch method {
                case "sessions.create":
                    let id = "chat-\(rows.count + 1)"
                    var entry: Object = ["sessionId": .string(id), "createdVia": .string("operator"), "chatType": .string("direct"),
                                         "createdAt": .integer(1_798_520_916_016), "updatedAt": .integer(1_798_520_916_016)]
                    entry["displayName"] = params["displayName"]
                    rows[key] = entry.merging(["key": .string(key), "agentId": .string("main"), "kind": .string("direct"),
                                               "archived": .boolean(false), "pinned": .boolean(false),
                                               "hasMessages": .boolean(false)]) { _, new in new }
                    return .object(["ok": .boolean(true), "key": .string(key), "sessionId": .string(id), "entry": .object(entry)])
                case "sessions.patch":
                    guard var row = rows[key], row["sessionId"] == params["expectedSessionId"] else { throw DirectHermesError.invalidResponse }
                    for field in ["category", "archived", "label", "pinned"] {
                        if let value = params[field] { row[field] = value == .null ? nil : value }
                    }
                    // A row names a labelled chat by its label.
                    if let label = row["label"] { row["displayName"] = label }
                    rows[key] = row
                    return .object(["ok": .boolean(true), "key": .string(key), "entry": .object(row)])
                case "sessions.describe": return .object(["session": rows[key].map(JSON.object) ?? .null])
                case "sessions.list":
                    return .object(["sessions": .array(rows.values.map(JSON.object)), "hasMore": .boolean(false), "nextOffset": .null])
                default: throw DirectHermesError.invalidResponse
                }
            }
        }

        func row(_ id: String) -> Object { rows.values.first { $0["sessionId"] == .string(id) } ?? [:] }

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
    }
}
