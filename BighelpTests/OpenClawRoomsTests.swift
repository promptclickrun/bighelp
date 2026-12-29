import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawRoomsTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    private func gateway(plugin: Bool = true, approve: Bool = true,
                         call: @escaping @MainActor (String, Object) async throws -> JSON = { _, _ in
                             throw DirectHermesError.invalidResponse
                         }) throws -> OpenClawGateway {
        let gateway = OpenClawGateway(scope: "rooms", call: call)
        let methods = ["agents.list", "sessions.list", "chat.history", "chat.send", "sessions.groups.list"]
            + (plugin ? ["bighelp.groups"] : [])
        let scopes = ["operator.read", "operator.write"] + (approve ? ["operator.approvals"] : [])
        _ = try gateway.receive(.object([
            "type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": .array(scopes.map(JSON.string))]),
                "features": .object(["methods": .array(methods.map(JSON.string))])])]))
        return gateway
    }

    @Test func nativeFoldersNeverGrantSharedExecution() async throws {
        let stock = try gateway(plugin: false)
        #expect(stock.roomCapabilities.isEmpty)
        await #expect(throws: DirectHermesError.rpcRejected(code: -32601)) {
            try await stock.roomRPC("groups.send", [:])
        }
        let read = try gateway(approve: false)
        #expect(!read.roomCapabilities.contains(.groupsSend))
        await #expect(throws: DirectHermesError.rpcRejected(code: 4030)) {
            try await read.roomRPC("groups.approve", [:])
        }
        let granted = try gateway()
        #expect(granted.roomCapabilities.count == 10)
        await #expect(throws: DirectHermesError.rpcRejected(code: -32601)) {
            try await granted.roomRPC("groups.peer.invite", [:])
        }
    }

    @Test func activityRequiresVerifiedRoomRunAndOmitsPrivateDetails() async throws {
        let key = "agent:main:bighelp-room:" + UUID().uuidString.lowercased()
        let run = UUID().uuidString
        let gateway = try gateway { name, params in
            #expect(name == "bighelp.groups")
            #expect(params["method"] == .string("groups.state"))
            #expect(params["input"] == .object(["room_id": .string("room")]))
            return .object(["room": .object(["room_id": .string("room")]), "room_attempts": .array([
                .object(["sessionKey": .string(key), "runId": .string(run), "memberId": .string("main"),
                         "taskId": .string("task"), "turnId": .string("turn"), "threadId": .string("thread"),
                         "executionGeneration": .integer(1), "sourceSequence": .integer(2)])
            ])])
        }
        let state = try await gateway.roomRPC("groups.state", ["room_id": .string("room")])
        #expect(state.object?["room_attempts"] == nil)
        let opened = try await gateway.roomRPC("groups.activity.open", ["roomId": .string("room")])
        let stream = try #require(opened.object?["streamId"]?.string)
        let input: Object = ["roomId": .string("room"), "streamId": .string(stream), "after": .integer(0), "limit": .integer(8)]
        var payload: Object = ["sessionKey": .string("different"), "runId": .string(run),
            "stream": .string("tool"), "data": .object(["phase": .string("start"), "toolCallId": .string("call"),
                "name": .string("read"), "args": .string("private details")])]
        gateway.roomActivity.observe("agent", payload)
        let page = try await gateway.roomRPC("groups.activity.poll", input)
        #expect(page.object?["events"]?.array?.count == 1)
        #expect(page.object?["events"]?.array?.first?.object?["kind"] == .string("member.responding"))
        payload["sessionKey"] = .string(key)
        gateway.roomActivity.observe("agent", payload)
        let retry = try await gateway.roomRPC("groups.activity.poll", input)
        #expect(retry.object?["events"]?.array?.count == 2)
        let tool = try #require(retry.object?["events"]?.array?.last?.object)
        #expect(tool["kind"] == .string("tool.started"))
        #expect(tool["tool"]?.object?["name"] == .string("read_file"))
        #expect(tool["arguments"]?.object?["state"] == .string("omitted_sensitive"))
        let bytes = try JSONEncoder().encode(retry)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("private details"))
        _ = try await gateway.roomRPC("groups.activity.close", input)
        await #expect(throws: WorkspaceClientError.ownerChanged) {
            try await gateway.roomRPC("groups.activity.poll", input)
        }
    }
}
