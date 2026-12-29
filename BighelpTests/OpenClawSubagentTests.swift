import Foundation
import Testing
@testable import Bighelp

/// Helpers (`sessions_spawn` children), as an OpenClaw 2026.12.22 Gateway listed and streamed them.
/// The rows, frames and refusals below were recorded from a real Gateway. Three things differ: the
/// socket sequence (removed), the working folder (a made-up path) and the history's in-flight run,
/// which keeps its ID, text and start and drops its copy of the events.
@MainActor
struct OpenClawSubagentTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    static let parentKey = "agent:main:bighelp:870e6d23-64a9-4f33-bb5d-47c75225f60f"
    static let parentID = "51704930-a395-4ac5-80c9-dab904a628e0"
    static let childKey = "agent:main:subagent:aa1735d1-7afd-4a08-9231-f7084cb9b529"
    static let childID = "7260a3fc-7e9e-4aad-9e93-23766723c0bd"
    static let run = "9775dbb1-5de6-4c81-b14f-5bb1de087385"
    /// A second helper, of another chat, that ran a command and was stopped.
    static let workerParentKey = "agent:main:bighelp:59c2568f-b794-4e5d-b31c-31f8c591802d"
    static let workerID = "66991df2-2cdd-41d8-a8f3-495e9852528b"
    static let workerRun = "ea0771d6-4207-4020-957d-a61becbe3aa5"

    /// `sessions.list {spawnedBy, subagentView: working}` while the helper ran: no `parentSessionId`, no `activeRunIds`.
    static let listed = #"""
    {"key":"agent:main:subagent:aa1735d1-7afd-4a08-9231-f7084cb9b529","sessionModelRevision":"TT3fhFl-scdNZYksaoKC9nyxWnOpT60t9dt0_p1F_L8","visibility":"shared","spawnedWorkspaceDir":"/home/sample/workspace","workspaceDir":"/home/sample/workspace","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":1,"subagentRole":"orchestrator","subagentControlScope":"children","createdVia":"spawn","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"}},"createdAt":1798511724128,"kind":"direct","label":"slow helper","classification":"subagent","agentId":"main","isMain":false,"isDock":false,"isBackground":true,"displayName":"slow helper","hasMessages":true,"updatedAt":1798511725479,"archived":false,"pinned":false,"sidebarRoot":false,"unread":false,"lastInteractionAt":1798511724127,"sessionId":"7260a3fc-7e9e-4aad-9e93-23766723c0bd","lifecycleRevision":"919f7a4b-f3d3-4d02-b537-184a345d27c6","abortedLastRun":false,"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","fastMode":false,"effectiveFastMode":false,"effectiveFastModeSource":"session","fastAutoOnSeconds":60,"parentSessionKey":"agent:main:bighelp:870e6d23-64a9-4f33-bb5d-47c75225f60f","effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":"auto","runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"snapshotAt":1798511726101,"status":"running","suppressErrorNotice":false,"subagentRunState":"active","hasActiveSubagentRun":true,"startedAt":1798511724284,"runtimeMs":660,"totalTokens":8284,"totalTokensFresh":true,"spawnedBy":"agent:main:bighelp:870e6d23-64a9-4f33-bb5d-47c75225f60f","controlOwnerSessionKey":"agent:main:bighelp:870e6d23-64a9-4f33-bb5d-47c75225f60f","activeModelProvider":"fake","activeModel":"fake-model","placement":{"state":"local","generation":0,"createdAtMs":1798511724798,"updatedAtMs":1798511724798,"stateChangedAtMs":1798511724798},"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":["agent:main:bighelp:870e6d23-64a9-4f33-bb5d-47c75225f60f"],"hasActiveRun":true,"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null}
    """#
    /// `chat.history` of the helper while it ran.
    static let history = #"""
    {"sessionKey":"agent:main:subagent:aa1735d1-7afd-4a08-9231-f7084cb9b529","sessionId":"7260a3fc-7e9e-4aad-9e93-23766723c0bd","messages":[{"role":"user","content":"SLOW please","timestamp":1798511724243,"idempotencyKey":"9775dbb1-5de6-4c81-b14f-5bb1de087385:user","__openclaw":{"senderIsOwner":false,"id":"63550af8-66ca-45de-8478-9182b41da288","idempotencyKey":"9775dbb1-5de6-4c81-b14f-5bb1de087385:user","recordTimestampMs":1798511725447,"transcriptPosition":{"source":"ZrFIFYH1yuBMxnO04ZG1VXzGobLAYRWG2VlJApM3QT8","rawSeq":5},"seq":1}}],"hasMore":false,"totalMessages":1,"pendingInputs":{"items":[],"total":0,"hasQueuedInput":false,"queuedCount":0},"inFlightRun":{"runId":"9775dbb1-5de6-4c81-b14f-5bb1de087385","text":"slow0 slow1 slow2 slow3 slow4 slow5 slow6","startedAt":1798511724800}}
    """#
    /// The helper's first frame. Every frame of a helper but its last names the chat that spawned it.
    static let started = #"""
    {"type":"event","event":"agent","payload":{"runId":"9775dbb1-5de6-4c81-b14f-5bb1de087385","sessionKey":"agent:main:subagent:aa1735d1-7afd-4a08-9231-f7084cb9b529","sessionId":"7260a3fc-7e9e-4aad-9e93-23766723c0bd","agentId":"main","stream":"lifecycle","data":{"phase":"start","startedAt":1798511725441},"seq":1,"ts":1798511725441,"spawnedBy":"agent:main:bighelp:870e6d23-64a9-4f33-bb5d-47c75225f60f"},"recipientProfileId":"gateway-owner"}
    """#
    static let firstWords = #"""
    {"type":"event","event":"chat","payload":{"runId":"9775dbb1-5de6-4c81-b14f-5bb1de087385","sessionKey":"agent:main:subagent:aa1735d1-7afd-4a08-9231-f7084cb9b529","agentId":"main","spawnedBy":"agent:main:bighelp:870e6d23-64a9-4f33-bb5d-47c75225f60f","seq":3,"state":"delta","deltaText":"slow0","message":{"role":"assistant","content":[{"type":"text","text":"slow0"}],"timestamp":1798511725531}},"recipientProfileId":"gateway-owner"}
    """#
    static let moreWords = #"""
    {"type":"event","event":"chat","payload":{"runId":"9775dbb1-5de6-4c81-b14f-5bb1de087385","sessionKey":"agent:main:subagent:aa1735d1-7afd-4a08-9231-f7084cb9b529","agentId":"main","spawnedBy":"agent:main:bighelp:870e6d23-64a9-4f33-bb5d-47c75225f60f","seq":4,"state":"delta","deltaText":" slow1"},"recipientProfileId":"gateway-owner"}
    """#
    /// Every model call ends with an empty replacement.
    static let cleared = #"""
    {"type":"event","event":"chat","payload":{"runId":"9775dbb1-5de6-4c81-b14f-5bb1de087385","sessionKey":"agent:main:subagent:aa1735d1-7afd-4a08-9231-f7084cb9b529","agentId":"main","spawnedBy":"agent:main:bighelp:870e6d23-64a9-4f33-bb5d-47c75225f60f","seq":123,"state":"delta","deltaText":"","replace":true,"message":{"role":"assistant","content":[{"type":"text","text":""}],"timestamp":1798511737614}},"recipientProfileId":"gateway-owner"}
    """#
    static let finished = #"""
    {"type":"event","event":"chat","payload":{"runId":"9775dbb1-5de6-4c81-b14f-5bb1de087385","sessionKey":"agent:main:subagent:aa1735d1-7afd-4a08-9231-f7084cb9b529","agentId":"main","seq":126,"state":"final","stopReason":"stop","message":{"role":"assistant","content":[{"type":"text","text":"slow0 slow1 slow2 slow3 slow4 slow5 slow6 slow7 slow8 slow9 slow10 slow11 slow12 slow13 slow14 slow15 slow16 slow17 slow18 slow19 slow20 slow21 slow22 slow23 slow24 slow25 slow26 slow27 slow28 slow29 slow30 slow31 slow32 slow33 slow34 slow35 slow36 slow37 slow38 slow39 slow40 slow41 slow42 slow43 slow44 slow45 slow46 slow47 slow48 slow49 slow50 slow51 slow52 slow53 slow54 slow55 slow56 slow57 slow58 slow59 slow60 slow61 slow62 slow63 slow64 slow65 slow66 slow67 slow68 slow69 slow70 slow71 slow72 slow73 slow74 slow75 slow76 slow77 slow78 slow79 slow80 slow81 slow82 slow83 slow84 slow85 slow86 slow87 slow88 slow89 slow90 slow91 slow92 slow93 slow94 slow95 slow96 slow97 slow98 slow99 slow100 slow101 slow102 slow103 slow104 slow105 slow106 slow107 slow108 slow109 slow110 slow111 slow112 slow113 slow114 slow115 slow116 slow117 slow118 slow119"}],"timestamp":1798511737678,"openclawDisplayContent":[]},"spawnedBy":"agent:main:bighelp:870e6d23-64a9-4f33-bb5d-47c75225f60f"},"recipientProfileId":"gateway-owner"}
    """#
    static let toolStarted = #"""
    {"type":"event","event":"agent","payload":{"runId":"ea0771d6-4207-4020-957d-a61becbe3aa5","sessionKey":"agent:main:subagent:2c8fd16a-c21c-4d56-bbbd-8a9362f06272","sessionId":"66991df2-2cdd-41d8-a8f3-495e9852528b","agentId":"main","stream":"lifecycle","data":{"phase":"start","startedAt":1798511967440},"seq":1,"ts":1798511967440,"spawnedBy":"agent:main:bighelp:59c2568f-b794-4e5d-b31c-31f8c591802d"},"recipientProfileId":"gateway-owner"}
    """#
    /// A helper's tool step reaches the chat's socket on `item`, never on `tool`.
    static let toolStep = #"""
    {"type":"event","event":"agent","payload":{"runId":"ea0771d6-4207-4020-957d-a61becbe3aa5","stream":"item","data":{"itemId":"tool:call_fake_23","toolCallId":"call_fake_23","name":"exec","kind":"tool","phase":"start","title":"Exec","status":"running","meta":"fixture slow tool","commandBearing":true,"startedAt":1798511967529},"sessionKey":"agent:main:subagent:2c8fd16a-c21c-4d56-bbbd-8a9362f06272","agentId":"main","seq":5,"ts":1798511967529,"spawnedBy":"agent:main:bighelp:59c2568f-b794-4e5d-b31c-31f8c591802d"},"recipientProfileId":"gateway-owner"}
    """#
    static let toolStopped = #"""
    {"type":"event","event":"chat","payload":{"runId":"ea0771d6-4207-4020-957d-a61becbe3aa5","sessionKey":"agent:main:subagent:2c8fd16a-c21c-4d56-bbbd-8a9362f06272","agentId":"main","seq":7,"state":"aborted","stopReason":"rpc"},"recipientProfileId":"gateway-owner"}
    """#

    static let steeringOff = #"{"code":"FORBIDDEN","message":"Active steering is disabled. Enable gateway.sessionControl.steeringEnabled explicitly."}"#
    static let stopped = #"{"ok":true,"aborted":true,"runIds":["ea0771d6-4207-4020-957d-a61becbe3aa5"]}"#
    static let nothingToStop = #"{"ok":true,"aborted":false,"runIds":[]}"#
    static let steerTaken = #"{"runId":"88912085-b7e2-4ee4-8ed8-cec1a24bb056","status":"started"}"#

    static func json(_ text: String) throws -> JSON { try JSONDecoder().decode(JSON.self, from: Data(text.utf8)) }

    @MainActor
    private final class Fixture {
        var row: Object
        /// A token pairing is refused the strict steering API; `false` stands for a Gateway that offers it.
        var steeringRefused = true
        var steerRun = OpenClawSubagentTests.run
        var writes: [(String, Object)] = []
        var reads: [String] = []
        var published: [DirectHermesWire.Message] = []
        var parent = OpenClawSession(id: OpenClawSubagentTests.parentID, profile: "default",
                                     key: OpenClawSubagentTests.parentKey, row: [:])
        private(set) var gateway: OpenClawGateway!

        init() throws {
            row = try #require(try OpenClawSubagentTests.json(OpenClawSubagentTests.listed).object)
            gateway = OpenClawGateway(scope: "test") { [unowned self] method, params in
                reads.append(method)
                switch method {
                case "sessions.list":
                    #expect(params["spawnedBy"] == .string(parent.key))
                    #expect(params["subagentView"] == .string("working"))
                    return .object(["sessions": .array([.object(row)]), "hasMore": .boolean(false)])
                case "sessions.describe": return .object(["session": .object(row)])
                case "chat.history": return try OpenClawSubagentTests.json(OpenClawSubagentTests.history)
                case "sessions.steerTarget":
                    if steeringRefused { throw try refusal(OpenClawSubagentTests.steeringOff) }
                    return .object(["target": .object(["runId": .string(steerRun),
                                                       "sessionId": .string(OpenClawSubagentTests.childID)])])
                case "sessions.steerActive":
                    writes.append((method, params))
                    return .object(["status": .string("accepted")])
                case "chat.send":
                    writes.append((method, params))
                    return try OpenClawSubagentTests.json(OpenClawSubagentTests.steerTaken)
                case "chat.abort":
                    writes.append((method, params))
                    return try OpenClawSubagentTests.json(OpenClawSubagentTests.stopped)
                default: throw DirectHermesError.invalidResponse
                }
            }
            let methods = ["agents.list", "sessions.list", "sessions.describe", "chat.history", "chat.send",
                           "chat.abort", "sessions.steerTarget", "sessions.steerActive"]
            let auth: Object = ["role": .string("operator"), "scopes": .array([.string("operator.read"), .string("operator.write")])]
            _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
                "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4), "auth": .object(auth),
                                    "features": .object(["methods": .array(methods.map(JSON.string))])])]))
            gateway.publish = { [unowned self] in published += $0 }
            parent.attached = true
            gateway.sessions[parent.id] = parent
            gateway.keyIndex[parent.key] = parent.id
        }

        /// The Gateway's refusal, read the way the adapter reads an `ok: false` reply on the socket.
        private func refusal(_ error: String) throws -> DirectHermesError {
            let frame: JSON = .object(["type": .string("res"), "id": .string("call"), "ok": .boolean(false),
                                       "error": try OpenClawSubagentTests.json(error)])
            guard case .failure(_, let code, _, let message) = try gateway.receive(frame).first else {
                return .invalidResponse
            }
            return .rpcRejected(code: code, message: message)
        }

        func events(_ recorded: String) throws -> [DirectHermesEvent] {
            try gateway.receive(try OpenClawSubagentTests.json(recorded)).compactMap {
                if case .event(let event) = $0 { event } else { nil }
            }
        }
    }

    @Test func aHelperTheGatewayListsIsShownWithItsRun() async throws {
        let fixture = try Fixture()
        let roster = try await fixture.gateway.subagent(fixture.parent, "subagent.list", [:])
        let rows = try #require(roster.object?["subagents"]?.array)
        let row = try #require(rows.first?.object)
        #expect(rows.count == 1)
        #expect(row["child_session_id"] == .string(Self.childID))
        // The list names no run. The helper's own history does, and Stop needs it.
        #expect(row["subagent_id"] == .string(Self.childID + ":" + Self.run))
        #expect(row["goal"] == .string("slow helper"))
        #expect(row["status"] == .string("running"))
        #expect(row["started_at"] == .number(1_798_511_724.284))
        #expect(row["accepting_steer"] == .boolean(true))
        #expect(fixture.gateway.sessions[Self.childID] == nil)
    }

    @Test func tailStopAndSteerReachTheListedHelper() async throws {
        let fixture = try Fixture()
        let gateway = fixture.gateway!
        let roster = try await gateway.subagent(fixture.parent, "subagent.list", [:])
        let row = try #require(roster.object?["subagents"]?.array?.first?.object)
        let params: Object = ["subagent_id": try #require(row["subagent_id"]), "text": .string("Check totals")]
        let tail = try await gateway.subagent(fixture.parent, "subagent.tail", params)
        #expect(tail.object?["messages"]?.array?.first?.object?["content"] == .string("SLOW please"))
        // This Gateway keeps the strict steering API from a token pairing, as it does for the chat itself.
        let steer = try await gateway.subagent(fixture.parent, "subagent.steer", params)
        #expect(steer.object?["status"] == .string("queued"))
        let stop = try await gateway.subagent(fixture.parent, "subagent.interrupt", params)
        #expect(stop.object?["found"] == .boolean(true))
        #expect(fixture.writes.map { $0.0 } == ["chat.send", "chat.abort"])
        for (_, target) in fixture.writes {
            #expect(target["sessionKey"] == .string(Self.childKey))
            #expect(target["sessionId"] == .string(Self.childID))
        }
        #expect(fixture.writes[0].1["queueMode"] == .string("steer"))
        #expect(fixture.writes[0].1["expectedSessionId"] == .string(Self.childID))
        #expect(fixture.writes[0].1["message"] == .string("Check totals"))
        #expect(fixture.writes[1].1["runId"] == .string(Self.run))
        // A command is never sent through chat.send, which would run it.
        let command = try await gateway.subagent(fixture.parent, "subagent.steer",
            ["subagent_id": try #require(row["subagent_id"]), "text": .string("/reset")])
        #expect(command.object?["status"] == .string("rejected"))
        #expect(fixture.writes.count == 2)
    }

    @Test func aGatewayThatOffersStrictSteeringUsesItForAHelper() async throws {
        let fixture = try Fixture()
        fixture.steeringRefused = false
        let roster = try await fixture.gateway.subagent(fixture.parent, "subagent.list", [:])
        let id = try #require(roster.object?["subagents"]?.array?.first?.object?["subagent_id"])
        let steer = try await fixture.gateway.subagent(fixture.parent, "subagent.steer",
                                                       ["subagent_id": id, "text": .string("Check totals")])
        #expect(steer.object?["status"] == .string("queued"))
        #expect(fixture.writes.map { $0.0 } == ["sessions.steerActive"])
        #expect(fixture.writes.first?.1["runId"] == .string(Self.run))
    }

    @Test func aHelperThatEndedIsNeitherStoppedNorSteered() async throws {
        let fixture = try Fixture()
        let roster = try await fixture.gateway.subagent(fixture.parent, "subagent.list", [:])
        let id = try #require(roster.object?["subagents"]?.array?.first?.object?["subagent_id"])
        // The row of a helper that was stopped, as the Gateway then listed it.
        fixture.row["status"] = .string("killed")
        fixture.row["hasActiveRun"] = .boolean(false)
        fixture.row["activeRunIds"] = .array([])
        fixture.row["endedAt"] = .integer(1_798_511_968_213)
        fixture.row["lastRunId"] = .string(Self.run)
        fixture.row["subagentRunState"] = nil
        fixture.row["hasActiveSubagentRun"] = nil
        let params: Object = ["subagent_id": id, "text": .string("Check totals")]
        let stop = try await fixture.gateway.subagent(fixture.parent, "subagent.interrupt", params)
        #expect(stop.object?["found"] == .boolean(false))
        let steer = try await fixture.gateway.subagent(fixture.parent, "subagent.steer", params)
        #expect(steer.object?["status"] == .string("rejected"))
        // Its saved steps still open.
        let tail = try await fixture.gateway.subagent(fixture.parent, "subagent.tail", params)
        #expect(tail.object?["messages"]?.array?.count == 1)
        #expect(fixture.writes.isEmpty)
    }

    @Test func aDifferentParentOrRunCannotReceiveTheControl() async throws {
        let fixture = try Fixture()
        fixture.steeringRefused = false
        let gateway = fixture.gateway!
        let roster = try await gateway.subagent(fixture.parent, "subagent.list", [:])
        let id = try #require(roster.object?["subagents"]?.array?.first?.object?["subagent_id"])
        let params: Object = ["subagent_id": id, "text": .string("Check totals")]
        fixture.steerRun = "replacement"
        let steer = try await gateway.subagent(fixture.parent, "subagent.steer", params)
        #expect(steer.object?["status"] == .string("rejected"))
        // A Gateway that lists run IDs says the child is on another run now.
        fixture.row["activeRunIds"] = .array([.string("replacement")])
        await #expect(throws: DirectHermesError.self) {
            _ = try await gateway.subagent(fixture.parent, "subagent.interrupt", params)
        }
        // A fork's row names its physical parent. Another transcript's child is not this chat's.
        fixture.row["parentSessionId"] = .string("another")
        await #expect(throws: DirectHermesError.self) {
            _ = try await gateway.subagent(fixture.parent, "subagent.tail", params)
        }
        let filtered = try await gateway.subagent(fixture.parent, "subagent.list", [:])
        #expect(filtered.object?["subagents"]?.array?.isEmpty == true)
        #expect(fixture.writes.isEmpty)
    }
}

extension OpenClawSubagentTests {
    /// Nothing asks for the list here: the chat is open, and the bot starts a helper.
    @Test func aHelperStartedWhileTheChatIsOpenShowsAtOnce() async throws {
        let fixture = try Fixture()
        let start = try #require(try fixture.events(Self.started).first)
        #expect(start.type == "subagent.start")
        #expect(start.sessionID == Self.parentID)
        #expect(start.payload["child_session_id"] == .string(Self.childID))
        #expect(start.payload["subagent_id"] == .string(Self.childID + ":" + Self.run))
        #expect(start.payload["status"] == .string("running"))
        // The start frame has no name for the helper. Its row does, and the chat gets it at once.
        for _ in 0..<100 where fixture.published.isEmpty { await Task.yield() }
        guard case .event(let named) = try #require(fixture.published.first) else { throw DirectHermesError.invalidResponse }
        #expect(named.type == "subagent.start")
        #expect(named.payload["goal"] == .string("slow helper"))
        #expect(named.payload["subagent_id"] == start.payload["subagent_id"])
        #expect(fixture.reads == ["sessions.describe"])

        let first = try #require(try fixture.events(Self.firstWords).first)
        #expect(first.type == "subagent.text" && first.payload["text"] == .string("slow0"))
        #expect(first.payload["goal"] == .string("slow helper"))
        let more = try #require(try fixture.events(Self.moreWords).first)
        #expect(more.payload["text"] == .string(" slow1"))
        #expect(try fixture.events(Self.cleared).isEmpty)
        let end = try #require(try fixture.events(Self.finished).first)
        #expect(end.type == "subagent.complete")
        #expect(end.payload["status"] == .string("completed"))
        #expect(end.payload["summary"]?.string?.hasPrefix("slow0 slow1 slow2") == true)
        #expect(try fixture.events(Self.finished).isEmpty)
        // Its saved steps open, by the same ID the events carried.
        let tail = try await fixture.gateway.subagent(fixture.parent, "subagent.tail",
                                                      ["subagent_id": try #require(start.payload["subagent_id"])])
        #expect(tail.object?["messages"]?.array?.count == 1)
        #expect(fixture.gateway.sessions[Self.childID] == nil)
    }

    @Test func aHelpersToolStepsShowAndItsStopEndsIt() async throws {
        let fixture = try Fixture()
        fixture.parent = OpenClawSession(id: "c65d3d88-6b5b-40b9-8360-9c5eaf23cf17", profile: "default",
                                         key: Self.workerParentKey, row: [:])
        fixture.parent.attached = true
        fixture.gateway.sessions[fixture.parent.id] = fixture.parent
        fixture.gateway.keyIndex[fixture.parent.key] = fixture.parent.id
        #expect(try fixture.events(Self.toolStarted).map(\.type) == ["subagent.start"])
        let step = try #require(try fixture.events(Self.toolStep).first)
        #expect(step.type == "subagent.tool")
        #expect(step.sessionID == fixture.parent.id)
        #expect(step.payload["tool_name"] == .string("exec"))
        #expect(step.payload["tool_count"] == .integer(1))
        #expect(step.payload["subagent_id"] == .string(Self.workerID + ":" + Self.workerRun))
        // The same step is never counted twice.
        #expect(try fixture.events(Self.toolStep).isEmpty)
        let end = try #require(try fixture.events(Self.toolStopped).first)
        #expect(end.type == "subagent.complete" && end.payload["status"] == .string("interrupted"))
    }

    @Test func aHelperOfAChatThatIsNotOpenStaysOut() async throws {
        let fixture = try Fixture()
        fixture.parent.attached = false
        #expect(try fixture.events(Self.started).isEmpty)
        #expect(try fixture.events(Self.firstWords).isEmpty)
        // Opened later, the chat reads its helpers from the list, and the stream follows from there.
        fixture.parent.attached = true
        _ = try await fixture.gateway.subagent(fixture.parent, "subagent.list", [:])
        let more = try #require(try fixture.events(Self.moreWords).first)
        #expect(more.type == "subagent.text" && more.sessionID == Self.parentID)
        fixture.parent.attached = false
        #expect(try fixture.events(Self.finished).isEmpty)
    }
}
