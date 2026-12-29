import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawTodayTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    @Test func activitiesCheckTheOwnerAndRedactHelperAndRoutineDetails() async throws {
        let key = "agent:main:bighelp:bot-chat"
        let child = "agent:other:subagent:task"
        let time = 1_790_000_000_000
        let gateway = OpenClawGateway(scope: "today") { method, fields in
            switch method {
            case "agents.list":
                return .object(["defaultId": .string("main"), "agents": .array([.object(["id": .string("main")])])])
            case "sessions.list":
                let parent: Object = ["key": .string(key), "sessionId": .string("chat"), "agentId": .string("main"),
                    "kind": .string("direct")]
                let helper: Object = ["key": .string(child), "sessionId": .string("worker"), "agentId": .string("other"),
                    "status": .string("done"), "parentSessionId": .string("chat"), "spawnedBy": .string(key),
                    "startedAt": .integer(time), "endedAt": .integer(time + 1000), "label": .string("Report")]
                var stale = helper
                stale["parentSessionId"] = .string("old")
                stale["sessionId"] = .string("wrong")
                return .object(["sessions": .array([.object(helper), .object(stale), .object(parent)])])
            case "chat.history":
                #expect(fields["sessionKey"] == .string(child))
                return .object(["sessionId": .string("worker"), "sessionKey": .string(child),
                    "messages": .array([.object(["role": .string("assistant"),
                        "content": .string("Done /home/name/private.txt TOKEN=secretToken"),
                        "__openclaw": .object(["seq": .integer(1)])])])])
            case "sessions.processes.list":
                #expect(fields["key"] == .string(key))
                let process: Object = ["instanceId": .string("inst"), "startedAt": .integer(time),
                    "endedAt": .integer(time + 3000), "status": .string("completed"), "name": .string("Build"),
                    "tail": .string("Saved /private/build"), "exitCode": .integer(0), "truncated": .boolean(true)]
                return .object(["sessionId": .string("chat"), "processes": .array([.object(process)])])
            case "cron.list":
                #expect(fields["agentId"] == .string("main"))
                return .object(["jobs": .array([
                    .object(["id": .string("ok"), "agentId": .string("main"), "name": .string("Checks")]),
                    .object(["id": .string("running"), "agentId": .string("main"), "name": .string("Morning"),
                             "state": .object(["runningAtMs": .integer(time - 10_000)])])
                ])])
            case "cron.runs":
                #expect(fields["scope"] == .string("all"))
                let run: Object = ["jobId": .string("ok"), "runAtMs": .integer(time), "ts": .integer(time + 2000),
                    "status": .string("error"), "error": .string("Failed at /secret/log")]
                var wrong = run
                wrong["jobId"] = .string("unrelated")
                return .object(["entries": .array([.object(run), .object(wrong)])])
            default: throw DirectHermesError.invalidResponse
            }
        }
        let methods = ["agents.list", "sessions.list", "chat.history", "cron.list", "cron.runs", "sessions.processes.list"]
        let auth: Object = ["role": .string("operator"), "scopes": .array([.string("operator.read")])]
        _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4), "auth": .object(auth),
                                "features": .object(["methods": .array(methods.map(JSON.string))])])]))
        let list = try await gateway.today(["agentId": .string("default"), "since": .integer(time / 1000)], detail: false)
        let items = try #require(list["items"]?.array)
        #expect(items.compactMap { $0.object?["state"]?.string } == ["running", "done", "failed", "done"])
        let process = try await gateway.today(["agentId": .string("default"),
            "id": .string("process:chat:\(time):inst")], detail: true)
        #expect(process["command"]?.object?["output"] == .string("Saved [path]"))
        #expect(process["command"]?.object?["outputTruncated"] == .boolean(true))
        let helper = try await gateway.today(["agentId": .string("default"),
            "id": .string("helper:worker:\(time)")], detail: true)
        #expect(helper["subagent"]?.object?["summary"]?.string == "Done [path] TOKEN=«redacted-secret»")
        let schedule = try await gateway.today(["agentId": .string("default"),
            "id": .string("cron:ok:\(time)")], detail: true)
        #expect(schedule["scheduled"]?.object?["error"] == .string("Failed at [path]"))
        await #expect(throws: WorkspaceClientError.self) {
            _ = try await gateway.today(["agentId": .string("default"),
                "id": .string("helper:wrong:\(time)")], detail: true)
        }
        let recent = try await gateway.today(["agentId": .string("default"),
            "since": .integer(time / 1000 + 10)], detail: false)
        #expect(recent["items"]?.array?.count == 1)
        #expect(gateway.sessions.isEmpty && gateway.helpers.isEmpty)
    }

    @Test func findsOlderProcessesVerifiedFormerParentsAndBoundRunsBeyondPageOne() async throws {
        let time = 1_790_000_000_000
        let prefix = "agent:main:bighelp:"
        var reads = Set<String>()
        let gateway = OpenClawGateway(scope: "today") { method, fields in
            switch method {
            case "agents.list":
                return .object(["defaultId": .string("main"), "agents": .array([.object(["id": .string("main")])])])
            case "sessions.list":
                var rows: [JSON] = (0..<15).map { index in
                    .object(["agentId": .string("main"), "kind": .string("direct"),
                             "key": .string(prefix + String(index)), "sessionId": .string("chat" + String(index)),
                             "updatedAt": .integer(time - index), "previousSessionId": .string("previous" + String(index))])
                }
                rows.append(.object(["spawnedBy": .string(prefix + "0"), "parentSessionId": .string("previous0"),
                    "agentId": .string("main"), "key": .string("agent:main:subagent:prior"), "sessionId": .string("child"),
                    "status": .string("done"), "startedAt": .integer(time)]))
                return .object(["sessions": .array(rows)])
            case "sessions.processes.list":
                let key = try #require(fields["key"]?.string)
                reads.insert(key)
                let suffix = String(key.dropFirst(prefix.count))
                let process: Object = ["name": .string("Old job"), "startedAt": .integer(time),
                    "status": .string("running"), "instanceId": .string("p")]
                return .object(["sessionId": .string("chat" + suffix),
                                "processes": .array(suffix == "14" ? [.object(process)] : [])])
            case "cron.list": return .object(["jobs": .array([])])
            case "cron.runs":
                var run: Object = ["jobId": .string("deleted"), "jobName": .string("Past job"),
                    "status": .string("ok"), "runAtMs": .integer(time), "ts": .integer(time + 1200)]
                if fields["offset"] == .integer(0) {
                    run["agentId"] = .string("other")
                    return .object(["entries": .array([.object(run)]), "hasMore": .boolean(true), "nextOffset": .integer(1)])
                }
                #expect(fields["offset"] == .integer(1))
                run["sessionKey"] = .string("agent:main:cron:deleted:run:one")
                var unknown = run
                unknown["jobId"] = .string("different")
                return .object(["entries": .array([.object(run), .object(unknown)]), "hasMore": .boolean(false)])
            default: throw DirectHermesError.invalidResponse
            }
        }
        let methods = ["agents.list", "sessions.list", "chat.history", "cron.list", "cron.runs", "sessions.processes.list"]
        let auth: Object = ["role": .string("operator"), "scopes": .array([.string("operator.read")])]
        _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4), "auth": .object(auth),
                                "features": .object(["methods": .array(methods.map(JSON.string))])])]))
        let result = try await gateway.today(["agentId": .string("default"), "since": .integer(time / 1000)], detail: false)
        let ids = try #require(result["items"]?.array?.compactMap { $0.object?["id"]?.string })
        #expect(Set(ids) == ["process:chat14:\(time):p", "helper:child:\(time)", "cron:deleted:\(time)"])
        #expect(reads.count == 15)
        #expect(result["truncated"] == .boolean(false))
        #expect(gateway.sessions.isEmpty && gateway.helpers.isEmpty)
    }
}

extension OpenClawTodayTests {
    /// `sessions.list {excludeCron, archived: all}` on an OpenClaw 2026.12.22 Gateway while a chat's
    /// helper ran, as recorded (the working folder is a made-up path). The helper's row names the
    /// chat that spawned it by key and carries no `parentSessionId`.
    static let listedWithHelper = #"""
    {"ts":1798511726188,"path":"(multiple)","count":2,"totalCount":2,"limitApplied":200,"nextOffset":null,"hasMore":false,"sessions":[{"key":"agent:main:subagent:aa1735d1-7afd-4a08-9231-f7084cb9b529","sessionModelRevision":"TT3fhFl-scdNZYksaoKC9nyxWnOpT60t9dt0_p1F_L8","visibility":"shared","spawnedWorkspaceDir":"/home/sample/workspace","workspaceDir":"/home/sample/workspace","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":1,"subagentRole":"orchestrator","subagentControlScope":"children","createdVia":"spawn","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"}},"createdAt":1798511724128,"kind":"direct","label":"slow helper","classification":"subagent","agentId":"main","isMain":false,"isDock":false,"isBackground":true,"displayName":"slow helper","hasMessages":true,"updatedAt":1798511725479,"archived":false,"pinned":false,"sidebarRoot":false,"unread":false,"lastInteractionAt":1798511724127,"sessionId":"7260a3fc-7e9e-4aad-9e93-23766723c0bd","lifecycleRevision":"919f7a4b-f3d3-4d02-b537-184a345d27c6","abortedLastRun":false,"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","fastMode":false,"effectiveFastMode":false,"effectiveFastModeSource":"session","fastAutoOnSeconds":60,"parentSessionKey":"agent:main:bighelp:870e6d23-64a9-4f33-bb5d-47c75225f60f","effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":"auto","runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"snapshotAt":1798511726188,"status":"running","suppressErrorNotice":false,"subagentRunState":"active","hasActiveSubagentRun":true,"startedAt":1798511724284,"runtimeMs":747,"totalTokens":8284,"totalTokensFresh":true,"spawnedBy":"agent:main:bighelp:870e6d23-64a9-4f33-bb5d-47c75225f60f","controlOwnerSessionKey":"agent:main:bighelp:870e6d23-64a9-4f33-bb5d-47c75225f60f","activeModelProvider":"fake","activeModel":"fake-model","placement":{"state":"local","generation":0,"createdAtMs":1798511724798,"updatedAtMs":1798511724798,"stateChangedAtMs":1798511724798},"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":["agent:main:bighelp:870e6d23-64a9-4f33-bb5d-47c75225f60f"],"hasActiveRun":true,"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null},{"key":"agent:main:bighelp:870e6d23-64a9-4f33-bb5d-47c75225f60f","sessionModelRevision":"bDUGs9VWEXAJhjegsCVYjKdqeNZoL-rboGGrfD02d8g","visibility":"shared","effectiveCommunication":{"send":"always","receive":"always"},"permissionModePending":false,"spawnDepth":0,"createdVia":"operator","createdActor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"},"owner":{"actor":{"type":"human","id":"gateway-owner","identity":{"type":"profile","id":"gateway-owner"},"avatarUrl":"/api/users/gateway-owner/avatar?v=1798511705463"}},"createdAt":1798511721126,"kind":"direct","classification":"direct","agentId":"main","isMain":false,"isDock":false,"isBackground":false,"displayName":"helper parent","hasMessages":true,"chatType":"direct","updatedAt":1798511724655,"archived":false,"pinned":false,"sidebarRoot":false,"unread":true,"lastInteractionAt":1798511721556,"lastActivityAt":1798511724394,"sessionId":"51704930-a395-4ac5-80c9-dab904a628e0","lifecycleRevision":"9105bb84-1c31-4c53-a7f1-e063ab853e40","systemSent":true,"abortedLastRun":false,"thinkingLevels":[{"id":"off","label":"off"},{"id":"ultra","label":"ultra"}],"thinkingOptions":["off","ultra"],"thinkingDefault":"off","effectiveFastMode":false,"effectiveFastModeSource":"default","fastAutoOnSeconds":60,"inputTokens":20,"outputTokens":2,"usageReport":{"state":"available"},"lastRunId":"012a8acc-2d0e-495e-aedc-d0cb654171a2","effectiveResponseUsage":"off","effectiveQueueMode":"steer","modelProvider":"fake","model":"fake-model","modelDisplayName":"Fake Model","modelOverrideSource":null,"runtimeSelectionLocked":false,"agentRuntime":{"id":"openclaw","cloudPlacementSupported":true,"cloudPlacementExecutionMode":"remote-exec","devicePlacement":{"requiredNodeCommands":[],"consumesWorkerSlot":false},"devicePlacementSupported":true,"source":"implicit"},"contextTokens":120000,"contextBudgetStatus":{"schemaVersion":1,"source":"pre-prompt-estimate","updatedAt":1798511723726,"provider":"fake","model":"fake-model","route":"fits","shouldCompact":false,"estimatedPromptTokens":17274,"contextTokenBudget":120000,"promptBudgetBeforeReserve":100000,"reserveTokens":20000,"effectiveReserveTokens":20000,"remainingPromptBudgetTokens":82726,"overflowTokens":0,"toolResultReducibleChars":0,"messageCount":0,"unwindowedMessageCount":0,"sessionId":"51704930-a395-4ac5-80c9-dab904a628e0"},"snapshotAt":1798511726188,"status":"done","suppressErrorNotice":false,"hasActiveSubagentRun":true,"startedAt":1798511723764,"endedAt":1798511724584,"runtimeMs":820,"totalTokens":11,"totalTokensFresh":true,"estimatedCostUsd":0,"childSessions":["agent:main:subagent:aa1735d1-7afd-4a08-9231-f7084cb9b529"],"placement":{"state":"local","generation":0,"createdAtMs":1798511722544,"updatedAtMs":1798511724543,"stateChangedAtMs":1798511722544},"hasBoard":false,"titlePending":false,"childOwnerSessionKeys":[],"hasActiveRun":false,"activeRunIds":[],"hiddenFromInvolvingMe":false,"sharingRole":"owner","sendDisabledReason":null,"workspaceReadDisabledReason":null}]}
    """#
    /// `chat.history` of that helper at the same moment, without its copy of the run's events.
    static let helperHistory = #"""
    {"sessionKey":"agent:main:subagent:aa1735d1-7afd-4a08-9231-f7084cb9b529","sessionId":"7260a3fc-7e9e-4aad-9e93-23766723c0bd","messages":[{"role":"user","content":"SLOW please","timestamp":1798511724243,"idempotencyKey":"9775dbb1-5de6-4c81-b14f-5bb1de087385:user","__openclaw":{"senderIsOwner":false,"id":"63550af8-66ca-45de-8478-9182b41da288","idempotencyKey":"9775dbb1-5de6-4c81-b14f-5bb1de087385:user","recordTimestampMs":1798511725447,"transcriptPosition":{"source":"ZrFIFYH1yuBMxnO04ZG1VXzGobLAYRWG2VlJApM3QT8","rawSeq":5},"seq":1}}],"hasMore":false,"totalMessages":1,"pendingInputs":{"items":[],"total":0,"hasQueuedInput":false,"queuedCount":0},"inFlightRun":{"runId":"9775dbb1-5de6-4c81-b14f-5bb1de087385","text":"slow0 slow1 slow2 slow3 slow4 slow5 slow6","startedAt":1798511724800}}
    """#

    @Test func aHelperTheGatewayListsShowsInActivities() async throws {
        let listed = try JSONDecoder().decode(JSON.self, from: Data(Self.listedWithHelper.utf8))
        let history = try JSONDecoder().decode(JSON.self, from: Data(Self.helperHistory.utf8))
        let gateway = OpenClawGateway(scope: "today") { method, fields in
            switch method {
            case "agents.list":
                return .object(["defaultId": .string("main"), "agents": .array([.object(["id": .string("main")])])])
            case "sessions.list": return listed
            case "chat.history":
                #expect(fields["sessionKey"] == .string("agent:main:subagent:aa1735d1-7afd-4a08-9231-f7084cb9b529"))
                return history
            default: throw DirectHermesError.invalidResponse
            }
        }
        let auth: Object = ["role": .string("operator"), "scopes": .array([.string("operator.read")])]
        _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4), "auth": .object(auth),
                "features": .object(["methods": .array(["agents.list", "sessions.list", "chat.history"].map(JSON.string))])])]))
        let list = try await gateway.today(["agentId": .string("default"), "since": .integer(1_798_500_000)], detail: false)
        let item = try #require(list["items"]?.array?.first?.object)
        #expect(list["items"]?.array?.count == 1)
        #expect(item["id"] == .string("helper:7260a3fc-7e9e-4aad-9e93-23766723c0bd:1798511724284"))
        #expect(item["kind"] == .string("subagent") && item["state"] == .string("running"))
        #expect(item["title"] == .string("slow helper"))
        let detail = try await gateway.today(["agentId": .string("default"), "id": try #require(item["id"])], detail: true)
        #expect(detail["subagent"]?.object?["model"] == .string("fake-model"))
        #expect(gateway.sessions.isEmpty && gateway.helpers.isEmpty)
    }
}
