import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawSubagentTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    @MainActor
    private final class Fixture {
        var row: Object = [
            "key": .string("agent:main:subagent:abc"), "agentId": .string("main"), "sessionId": .string("child"),
            "spawnedBy": .string("agent:main:parent"), "parentSessionId": .string("parent"),
            "hasActiveRun": .boolean(true), "activeRunIds": .array([.string("running")])
        ]
        var steerRun = "running"
        var writes: [(String, Object)] = []
        var parent = OpenClawSession(id: "parent", profile: "default", key: "agent:main:parent", row: [:])

        func gateway() throws -> OpenClawGateway {
            let gateway = OpenClawGateway(scope: "test") { [self] method, params in
                switch method {
                case "sessions.list":
                    #expect(params["spawnedBy"] == .string(parent.key))
                    #expect(params["subagentView"] == .string("working"))
                    return .object(["sessions": .array([.object(row)])])
                case "sessions.describe": return .object(["session": .object(row)])
                case "chat.history":
                    return .object(["sessionId": .string("child"), "sessionKey": .string("agent:main:subagent:abc"),
                        "messages": .array([.object(["role": .string("assistant"), "content": .string("Progress"),
                            "__openclaw": .object(["seq": .integer(1)])])])])
                case "sessions.steerTarget":
                    return .object(["target": .object(["runId": .string(steerRun), "sessionId": .string("child")])])
                case "sessions.steerActive":
                    writes.append((method, params))
                    return .object(["status": .string("accepted")])
                case "chat.abort":
                    writes.append((method, params))
                    return .object(["aborted": .boolean(true)])
                default: throw DirectHermesError.invalidResponse
                }
            }
            let methods = ["agents.list", "sessions.list", "sessions.describe", "chat.history", "chat.send",
                           "chat.abort", "sessions.steerTarget", "sessions.steerActive"]
            let auth: Object = ["role": .string("operator"), "scopes": .array([.string("operator.read"), .string("operator.write")])]
            _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
                "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4), "auth": .object(auth),
                                    "features": .object(["methods": .array(methods.map(JSON.string))])])]))
            parent.attached = true
            gateway.sessions[parent.id] = parent
            return gateway
        }
    }

    @Test func rosterTailStopAndSteerAreBoundToTheChild() async throws {
        let fixture = Fixture()
        let gateway = try fixture.gateway()
        let roster = try await gateway.subagent(fixture.parent, "subagent.list", [:])
        let row = try #require(roster.object?["subagents"]?.array?.first?.object)
        #expect(row["accepting_steer"] == .boolean(true))
        #expect(gateway.sessions["child"] == nil)
        let params: Object = ["subagent_id": try #require(row["subagent_id"]), "text": .string("Check totals")]
        let tail = try await gateway.subagent(fixture.parent, "subagent.tail", params)
        #expect(tail.object?["messages"]?.array?.first?.object?["content"] == .string("Progress"))
        let steer = try await gateway.subagent(fixture.parent, "subagent.steer", params)
        #expect(steer.object?["status"] == .string("queued"))
        let stop = try await gateway.subagent(fixture.parent, "subagent.interrupt", params)
        #expect(stop.object?["found"] == .boolean(true))
        #expect(fixture.writes.map { $0.0 } == ["sessions.steerActive", "chat.abort"])
        for (_, target) in fixture.writes {
            #expect(target["sessionKey"] == .string("agent:main:subagent:abc"))
            #expect(target["sessionId"] == .string("child"))
            #expect(target["runId"] == .string("running"))
        }
    }

    @Test func aDifferentParentOrRunCannotReceiveTheControl() async throws {
        let fixture = Fixture()
        let gateway = try fixture.gateway()
        let roster = try await gateway.subagent(fixture.parent, "subagent.list", [:])
        let id = try #require(roster.object?["subagents"]?.array?.first?.object?["subagent_id"])
        let params: Object = ["subagent_id": id, "text": .string("Check totals")]
        fixture.steerRun = "replacement"
        let steer = try await gateway.subagent(fixture.parent, "subagent.steer", params)
        #expect(steer.object?["status"] == .string("rejected"))
        fixture.row["activeRunIds"] = .array([.string("replacement")])
        await #expect(throws: DirectHermesError.self) {
            _ = try await gateway.subagent(fixture.parent, "subagent.interrupt", params)
        }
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
    @Test func streamUsesCurrentParentAndDoesNotReplaySnapshotsOrCompletedRuns() async throws {
        let context = Fixture()
        let gateway = try context.gateway()
        _ = try await gateway.subagent(context.parent, "subagent.list", [:])
        var payload: Object = ["sessionKey": .string("agent:main:subagent:abc"),
            "sessionId": .string("child"), "runId": .string("running"), "state": .string("delta"),
            "message": .object(["content": .string("Part")])]
        guard case .event(let first) = try gateway.activity("chat", payload).first else {
            throw DirectHermesError.invalidResponse
        }
        #expect(first.type == "subagent.text")
        #expect(first.sessionID == "parent")
        #expect(first.payload["text"] == .string("Part"))
        _ = try await gateway.subagent(context.parent, "subagent.list", [:])
        #expect(try gateway.activity("chat", payload).isEmpty)
        payload["message"] = .object(["content": .string("Part two")])
        payload["sessionId"] = .string("other")
        #expect(try gateway.activity("chat", payload).isEmpty)
        payload["sessionId"] = .string("child")
        payload["runId"] = .string("other-run")
        #expect(try gateway.activity("chat", payload).isEmpty)
        payload["runId"] = .string("running")
        context.parent.attached = false
        #expect(try gateway.activity("chat", payload).isEmpty)
        context.parent.attached = true
        payload["state"] = .string("final")
        guard case .event(let last) = try gateway.activity("chat", payload).first else {
            throw DirectHermesError.invalidResponse
        }
        #expect(last.type == "subagent.complete")
        #expect(last.payload["summary"] == .string("Part two"))
        #expect(try gateway.activity("chat", payload).isEmpty)
    }
}
