import Foundation
import Testing
@testable import Bighelp

/// A Gateway that answers each call from a closure, and reads a refusal the way the adapter reads
/// an `ok: false` reply on the socket.
@MainActor
final class OpenClawScriptedGateway {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    var calls: [(method: String, params: Object)] = []
    var published: [DirectHermesWire.Message] = []
    var answer: (String, Object) throws -> JSON = { _, _ in throw DirectHermesError.invalidResponse }
    /// The Gateway's bots, as `agents.list` rows. The first is the default one.
    var agents: [JSON] = [.object(["id": .string("main")]), .object(["id": .string("helper")])]
    var mainKey = "main"
    var sessionScope = "per-sender"
    private(set) var gateway: OpenClawGateway!

    init(methods: [String], scopes: [String] = ["operator.read", "operator.write", "operator.approvals", "operator.questions"]) throws {
        gateway = OpenClawGateway(scope: "scripted") { [unowned self] method, params in
            calls.append((method, params))
            if method == "agents.list" {
                return .object(["defaultId": agents.first?.object?["id"] ?? .null, "agents": .array(agents),
                                "mainKey": .string(mainKey), "scope": .string(sessionScope)])
            }
            return try answer(method, params)
        }
        _ = try gateway.receive(.object([
            "type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": .array(scopes.map(JSON.string))]),
                "features": .object(["methods": .array((["agents.list", "sessions.list", "chat.history"] + methods).map(JSON.string))])])]))
        gateway.publish = { [unowned self] in published += $0 }
    }

    static func json(_ text: String) throws -> JSON { try JSONDecoder().decode(JSON.self, from: Data(text.utf8)) }

    func refusal(_ error: String) throws -> DirectHermesError {
        let frame: JSON = .object(["type": .string("res"), "id": .string("call"), "ok": .boolean(false),
                                   "error": try Self.json(error)])
        guard case .failure(_, let code, _, let message) = try gateway.receive(frame).first else { return .invalidResponse }
        return .rpcRejected(code: code, message: message)
    }

    func events(_ frame: JSON) throws -> [DirectHermesEvent] {
        try gateway.receive(frame).compactMap { if case .event(let event) = $0 { event } else { nil } }
    }

    func events(_ recorded: String) throws -> [DirectHermesEvent] { try events(try Self.json(recorded)) }

    var methods: [String] { calls.map(\.method).filter { $0 != "agents.list" } }
}

/// Work beside the reply, as an OpenClaw 2026.12.22 Gateway answered: a side task started while the
/// chat worked, and the chat's background commands. Rows, replies, frames and refusals were recorded
/// from a real Gateway. Three things differ: the socket sequence (removed), the working folder (a
/// made-up path), and the side chat's key, which the app chooses and the Gateway echoes.
@MainActor
struct OpenClawBackgroundWorkTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    static let chatKey = "agent:main:bighelp:762bd090-51be-4e27-916c-57a63f1c07f8"
    static let chatID = "99e1f392-97c4-438d-997a-de6233e783f1"
    /// `sessions.describe` of the chat while it streamed a reply.
    static let working = #"""
    {"key":"agent:main:bighelp:762bd090-51be-4e27-916c-57a63f1c07f8","sessionModelRevision":"CbI0_7xnXarJs8S4NHRvQDOdZrZsbFNOLJrWv6szvMM","visibility":"shared","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"}},"createdAt":1798512818178,"kind":"direct","classification":"direct","agentId":"main","isMain":false,"isDock":false,"isBackground":false,"displayName":"side parent","hasMessages":true,"chatType":"direct","updatedAt":1798512819400,"archived":false,"pinned":false,"sidebarRoot":false,"unread":true,"lastInteractionAt":1798512819389,"lastActivityAt":1798512819389,"sessionId":"99e1f392-97c4-438d-997a-de6233e783f1","lifecycleRevision":"678a1afa-60fa-4a50-a16a-aaf3cad4296b","systemSent":true,"abortedLastRun":false,"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"inputTokens":10,"outputTokens":1,"usageReport":{"state":"available"},"effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"contextBudgetStatus":{"schemaVersion":1,"source":"pre-prompt-estimate","updatedAt":1798512819041,"provider":"fake","model":"fake-model","route":"fits","shouldCompact":false,"estimatedPromptTokens":17255,"contextTokenBudget":120000,"promptBudgetBeforeReserve":100000,"reserveTokens":20000,"effectiveReserveTokens":20000,"remainingPromptBudgetTokens":82745,"overflowTokens":0,"toolResultReducibleChars":0,"messageCount":0,"unwindowedMessageCount":0,"sessionId":"99e1f392-97c4-438d-997a-de6233e783f1"},"snapshotAt":1798512819634,"status":"running","suppressErrorNotice":false,"startedAt":1798512819389,"totalTokens":175,"totalTokensFresh":true,"estimatedCostUsd":0,"activeModelProvider":"fake","activeModel":"fake-model","placement":{"state":"local","generation":0,"createdAtMs":1798512818924,"updatedAtMs":1798512819497,"stateChangedAtMs":1798512818924},"activitySummary":{"state":"unavailable","canEnsure":true},"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":[],"hasActiveRun":true,"activeRunIds":["d5d1e06b-a7b3-47b2-b840-830fb190423e"],"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null}
    """#
    /// A fork of a working chat needs `forkFrom`.
    static let stillActive = #"{"code":"UNAVAILABLE","message":"Parent session agent:main:bighelp:762bd090-51be-4e27-916c-57a63f1c07f8 is still active; try again in a moment."}"#
    static let forked = #"""
    {"ok":true,"key":"agent:main:bighelp-side:dc537e1a-b444-4e2a-8e8b-3f4d46283b17","sessionId":"39efc920-7760-4459-bd76-d01acc65a65b","entry":{"sessionId":"39efc920-7760-4459-bd76-d01acc65a65b","lifecycleRevision":"bd51464f-db65-41e9-9fda-48ac33058956","updatedAt":1798512819702,"sessionRoot":"/home/sample/workspace","delivery":{"kind":"none"},"createdVia":"operator","createdActor":{"type":"human","source":"profile","id":"gateway-owner"},"createdAt":1798512819702,"skillLibrarySelections":[],"spawnDepth":0,"modelOverrideSource":"default","parentSessionKey":"agent:main:bighelp:762bd090-51be-4e27-916c-57a63f1c07f8","parentSessionId":"99e1f392-97c4-438d-997a-de6233e783f1","forkSource":{"sessionKey":"agent:main:bighelp:762bd090-51be-4e27-916c-57a63f1c07f8","sessionId":"99e1f392-97c4-438d-997a-de6233e783f1"},"totalTokensFresh":false,"forkedFromParent":true},"runStarted":false,"publicRead":false,"resolved":{"modelProvider":"fake","model":"fake-model"}}
    """#
    static let sideStarted = #"{"runId":"23fa9a6d-0a13-41a4-a3da-b85b500baf67","status":"started","messageSeq":3}"#
    static let sideFinished = #"""
    {"type":"event","event":"chat","payload":{"runId":"23fa9a6d-0a13-41a4-a3da-b85b500baf67","sessionKey":"agent:main:bighelp-side:dc537e1a-b444-4e2a-8e8b-3f4d46283b17","agentId":"main","seq":11,"state":"final","stopReason":"stop","message":{"role":"assistant","content":[{"type":"text","text":"SIDE"}],"timestamp":1798512820099,"openclawDisplayContent":[]}},"recipientProfileId":"gateway-owner"}
    """#

    /// Answers `sessions.create` as the Gateway did: a plain fork of a chat that works is refused.
    private func sideTasks(chatWorks: Bool = true) throws -> (OpenClawScriptedGateway, OpenClawSession) {
        let scripted = try OpenClawScriptedGateway(methods: ["sessions.create", "sessions.describe", "chat.send"])
        let chat = try scripted.gateway.remember(try #require(try OpenClawScriptedGateway.json(Self.working).object),
                                                 profile: "default")
        chat.attached = true
        scripted.answer = { [unowned scripted] method, params in
            switch method {
            case "sessions.create":
                #expect(params["parentSessionKey"] == .string(Self.chatKey) && params["fork"] == .boolean(true))
                if chatWorks, params["forkFrom"] == nil { throw try scripted.refusal(Self.stillActive) }
                var reply = try #require(try OpenClawScriptedGateway.json(Self.forked).object)
                reply["key"] = params["key"]
                return .object(reply)
            case "chat.send": return try OpenClawScriptedGateway.json(Self.sideStarted)
            default: throw DirectHermesError.invalidResponse
            }
        }
        return (scripted, chat)
    }

    private func finish(_ scripted: OpenClawScriptedGateway) throws -> [DirectHermesEvent] {
        var frame = try #require(try OpenClawScriptedGateway.json(Self.sideFinished).object)
        var payload = try #require(frame["payload"]?.object)
        payload["sessionKey"] = try #require(scripted.calls.last { $0.method == "chat.send" }?.params["sessionKey"])
        frame["payload"] = .object(payload)
        return try scripted.events(.object(frame))
    }

    @Test func aBackgroundTaskRunsBesideAChatThatWorks() async throws {
        let (scripted, chat) = try sideTasks()
        #expect(chat.running)
        let receipt = try await scripted.gateway.turn(chat, method: "prompt.background",
                                                      params: ["text": .string("Reply with exactly SIDE.")])
        #expect(receipt.object?["task_id"] == .string("23fa9a6d-0a13-41a4-a3da-b85b500baf67"))
        // One create: the app knew the chat worked, so it asked for the last finished turn at once.
        #expect(scripted.methods == ["sessions.create", "chat.send"])
        #expect(scripted.calls.first { $0.method == "sessions.create" }?.params["forkFrom"] == .string("last-completed"))
        let done = try #require(try finish(scripted).first)
        #expect(done.type == "background.complete" && done.sessionID == Self.chatID)
        #expect(done.payload["text"] == .string("SIDE"))
        #expect(done.payload["task_id"] == receipt.object?["task_id"])
        #expect(done.payload["question"] == .string("Reply with exactly SIDE."))
    }

    @Test func aBackgroundTaskStillStartsWhenTheChatBeganToWorkUnseen() async throws {
        let (scripted, chat) = try sideTasks()
        // What the app last heard: the chat is idle. Another device has since sent it a message.
        chat.row["hasActiveRun"] = .boolean(false)
        chat.row["activeRunIds"] = .array([])
        #expect(!chat.running)
        let receipt = try await scripted.gateway.turn(chat, method: "prompt.background",
                                                      params: ["text": .string("Reply with exactly SIDE.")])
        #expect(receipt.object?["task_id"] == .string("23fa9a6d-0a13-41a4-a3da-b85b500baf67"))
        let creates = scripted.calls.filter { $0.method == "sessions.create" }
        #expect(creates.count == 2 && creates[0].params["forkFrom"] == nil)
        #expect(creates[1].params["forkFrom"] == .string("last-completed"))
        #expect(creates[0].params["key"] == creates[1].params["key"])
        #expect(try finish(scripted).first?.payload["text"] == .string("SIDE"))
    }

    @Test func anIdleChatStillForksWhole() async throws {
        let (scripted, chat) = try sideTasks(chatWorks: false)
        chat.row["hasActiveRun"] = .boolean(false)
        _ = try await scripted.gateway.turn(chat, method: "prompt.background", params: ["text": .string("Reply with exactly SIDE.")])
        let creates = scripted.calls.filter { $0.method == "sessions.create" }
        #expect(creates.count == 1 && creates[0].params["forkFrom"] == nil)
    }
}

extension OpenClawBackgroundWorkTests {
    static let commandsChatKey = "agent:main:bighelp:9963c4a0-db21-4208-9fcb-cc76c1aab48d"
    /// `sessions.processes.list {key, agentId}`: one command still runs, one finished.
    static let commands = #"""
    {"sessionId":"98e8a868-5c48-4a8f-b123-ab26afd26319","processes":[{"processId":"tidy-dune:a01c82a01cff","instanceId":"fd4111b7-3742-4e22-a41a-1e0905ca35c5","name":"sleep 90;","status":"running","startedAt":1798511862384,"tail":"","truncated":false,"canStop":true},{"processId":"nova-mist:a01c82a01cff","instanceId":"a058771c-33f2-436d-aa48-5b9b6a95df5a","name":"echo quick-one;","status":"completed","startedAt":1798511863301,"endedAt":1798511864393,"tail":"quick-one\nquick-two\n","truncated":false,"canStop":false,"exitCode":0,"exitSignal":null,"exitReason":"exit"}],"truncated":false}
    """#
    static let oneRunning = #"""
    {"sessionId":"80bacf57-b05a-46d2-81ca-8763a38f3f7b","processes":[{"processId":"tender-cloud:a01c82a01cff","instanceId":"7642eeb2-f349-46d2-8f85-d45d889d1500","name":"sleep 90;","status":"running","startedAt":1798511897943,"tail":"","truncated":false,"canStop":true}],"truncated":false}
    """#
    /// The same list after `sessions.processes.stop` answered `{"requested":true}`.
    static let oneStopped = #"""
    {"sessionId":"80bacf57-b05a-46d2-81ca-8763a38f3f7b","processes":[{"processId":"tender-cloud:a01c82a01cff","instanceId":"7642eeb2-f349-46d2-8f85-d45d889d1500","name":"sleep 90;","status":"killed","startedAt":1798511897943,"endedAt":1798511899240,"tail":"","truncated":false,"canStop":false,"exitCode":null,"exitSignal":"SIGTERM","exitReason":"manual-cancel"}],"truncated":false}
    """#
    static let chatChanged = #"{"code":"INVALID_REQUEST","message":"Session changed; refresh the process list before stopping a process."}"#

    private func chat(_ scripted: OpenClawScriptedGateway, id: String) throws -> OpenClawSession {
        let chat = try scripted.gateway.remember(["key": .string(Self.commandsChatKey), "sessionId": .string(id),
                                                  "agentId": .string("main")], profile: "default")
        chat.attached = true
        return chat
    }

    @Test func theChatListsItsBackgroundCommands() async throws {
        let scripted = try OpenClawScriptedGateway(methods: ["sessions.processes.list", "sessions.processes.stop"])
        let chat = try chat(scripted, id: "98e8a868-5c48-4a8f-b123-ab26afd26319")
        scripted.answer = { method, params in
            #expect(method == "sessions.processes.list")
            // The Gateway refuses any other field, `sessionKey` included.
            #expect(params == ["key": .string(Self.commandsChatKey), "agentId": .string("main")])
            return try OpenClawScriptedGateway.json(Self.commands)
        }
        #expect(try await scripted.gateway.rpc("process.list", ["session_id": .string(chat.id)])
            .object?["processes"]?.array?.count == 2)
        // Read with the chat's own reader, as the In the background chip does, a minute after the first began.
        let now = Date(timeIntervalSince1970: 1_798_511_922.384)
        let commands = try #require(ChatBackgroundCommand.list(
            try await scripted.gateway.commands(chat, "process.list", [:], now: now), now: now))
        #expect(commands.map(\.id) == ["tidy-dune:a01c82a01cff", "nova-mist:a01c82a01cff"])
        #expect(commands.map(\.command) == ["sleep 90;", "echo quick-one;"])
        #expect(commands.map(\.isRunning) == [true, false])
        // Hermes sends how long a command has run; the Gateway's start time comes back out of it.
        #expect(commands[0].startedAt == Date(timeIntervalSince1970: 1_798_511_862.384))
        #expect(commands[1].exitCode == 0 && commands[1].completionReason == "exited")
        #expect(commands[1].output == "quick-one\nquick-two\n")
    }

    @Test func stoppingABackgroundCommandNamesItsInstance() async throws {
        let scripted = try OpenClawScriptedGateway(methods: ["chat.send", "sessions.processes.list", "sessions.processes.stop"])
        let chat = try chat(scripted, id: "80bacf57-b05a-46d2-81ca-8763a38f3f7b")
        var stopped = false
        scripted.answer = { method, params in
            if method == "sessions.processes.list" {
                return try OpenClawScriptedGateway.json(stopped ? Self.oneStopped : Self.oneRunning)
            }
            #expect(method == "sessions.processes.stop")
            #expect(params == ["key": .string(Self.commandsChatKey), "agentId": .string("main"),
                               "sessionId": .string("80bacf57-b05a-46d2-81ca-8763a38f3f7b"),
                               "processId": .string("tender-cloud:a01c82a01cff"),
                               "instanceId": .string("7642eeb2-f349-46d2-8f85-d45d889d1500")])
            stopped = true
            return .object(["requested": .boolean(true)])
        }
        let stop: Object = ["session_id": .string(chat.id), "process_id": .string("tender-cloud:a01c82a01cff")]
        #expect(try await scripted.gateway.rpc("process.kill", stop).object?["status"] == .string("killed"))
        #expect(try await scripted.gateway.rpc("process.kill", stop).object?["status"] == .string("already_exited"))
        #expect(scripted.methods.filter { $0 == "sessions.processes.stop" }.count == 1)
        let unknown = try await scripted.gateway.rpc("process.kill",
            ["session_id": .string(chat.id), "process_id": .string("no-such:000000000000")])
        #expect(unknown.object?["status"] == .string("not_found"))
        let now = Date(timeIntervalSince1970: 1_798_511_900)
        let listed = try #require(ChatBackgroundCommand.list(
            try await scripted.gateway.commands(chat, "process.list", [:], now: now), now: now))
        #expect(listed.first?.isRunning == false && listed.first?.completionReason == "killed")
    }

    @Test func aPairingThatOnlyReadsListsCommandsAndCannotStopThem() async throws {
        let scripted = try OpenClawScriptedGateway(methods: ["chat.send", "sessions.processes.list", "sessions.processes.stop"],
                                                   scopes: ["operator.read"])
        let chat = try chat(scripted, id: "80bacf57-b05a-46d2-81ca-8763a38f3f7b")
        scripted.answer = { _, _ in try OpenClawScriptedGateway.json(Self.oneRunning) }
        let listed = try await scripted.gateway.rpc("process.list", ["session_id": .string(chat.id)])
        #expect(listed.object?["processes"]?.array?.count == 1)
        await #expect(throws: DirectHermesError.rpcRejected(code: 4030)) {
            _ = try await scripted.gateway.rpc("process.kill",
                ["session_id": .string(chat.id), "process_id": .string("tender-cloud:a01c82a01cff")])
        }
        #expect(!scripted.methods.contains("sessions.processes.stop"))
    }

    @Test func commandsOfANewerChatUnderTheSameKeyAreNotShown() async throws {
        let scripted = try OpenClawScriptedGateway(methods: ["sessions.processes.list", "sessions.processes.stop"])
        let chat = try chat(scripted, id: "an-earlier-chat")
        scripted.answer = { _, _ in try OpenClawScriptedGateway.json(Self.oneRunning) }
        await #expect(throws: DirectHermesError.self) {
            _ = try await scripted.gateway.rpc("process.list", ["session_id": .string(chat.id)])
        }
        await #expect(throws: DirectHermesError.self) {
            _ = try await scripted.gateway.rpc("process.kill",
                ["session_id": .string(chat.id), "process_id": .string("tender-cloud:a01c82a01cff")])
        }
        #expect(!scripted.methods.contains("sessions.processes.stop"))
    }

    @Test func aGatewayWithoutProcessListsSaysSo() async throws {
        let scripted = try OpenClawScriptedGateway(methods: [])
        let chat = try chat(scripted, id: "98e8a868-5c48-4a8f-b123-ab26afd26319")
        // The chat stops asking on -32601, as it does on a Hermes too old to have the method.
        await #expect(throws: DirectHermesError.rpcRejected(code: -32601)) {
            _ = try await scripted.gateway.rpc("process.list", ["session_id": .string(chat.id)])
        }
    }
}
