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
