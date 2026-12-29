import Foundation
import Testing
@testable import Bighelp

@MainActor
struct CrossComputerRoomsTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    @MainActor
    final class Fixture {
        let home = UUID(), peer = UUID()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var current = true
        var homeIsOpenClaw = false
        var peerIsOpenClaw = true
        var calls: [String] = []
        var prompts: [String] = []
        var forwarded: [WorkspaceOperation] = []
        var execute: CrossComputerRooms.Execute?
        var roomID = "room-mixed"
        var authority = String(repeating: "a", count: 64)
        var relay: CrossComputerRooms!

        func install() {
            relay = CrossComputerRooms(home: home, scopeID: authority, directory: url, deviceOnly: homeIsOpenClaw,
                isOpenClaw: { [unowned self] in $0 == home ? homeIsOpenClaw : peerIsOpenClaw },
                scope: { [unowned self] in $0 == home ? authority : String(repeating: "b", count: 64) },
                current: { [unowned self] in current },
                execute: { [unowned self] room, attempt, turn, admitted in
                    calls.append(attempt.memberID)
                    prompts.append(try room.prompt(attempt))
                    if let execute { return try await execute(room, attempt, turn, admitted) }
                    try admitted()
                    return "Hello from " + attempt.memberID
                })
        }

        func remove() {
            relay.retire()
            try? FileManager.default.removeItem(at: url)
        }

        func rpc(_ operation: WorkspaceOperation, _ fields: Object = [:]) async throws -> Object {
            var input = fields
            if ![.groupsList, .groupsCapabilities].contains(operation) { input["room_id"] = .string(roomID) }
            return try await relay.perform(operation, input) { [unowned self] method, _ in
                forwarded.append(method)
                if method == .groupsList { return ["rooms": .array([]), "next_offset": .null] }
                return ["hosted": .boolean(true)]
            }
        }

        var candidate: HermesBotModePeerCandidate {
            .init(hostID: peer.uuidString, hostName: "Second", profileID: "default", name: "Scout")
        }

        func create() async throws -> HermesBotModeRoomMember {
            let local = HermesBotModeRoomMember(memberID: "default", profile: "default", handle: "scout",
                displayName: "Scout", target: ["kind": .string("local"), "profile": .string("default")])
            let seats = try #require(try relay.memberSeats([candidate], beside: [local]))
            let result = try await rpc(.groupsCreate, ["members": try CrossComputerRoom.encode([local] + seats),
                                                       "name": .string("Two computers")])
            let state = try JSONDecoder().decode(HermesBotModeRoomState.self,
                from: JSONEncoder().encode(result["room"]))
            try HermesBotModeWireCodec.room(state)
            #expect(relay.capabilities(for: state)?.supportsNativeExecution == true)
            #expect(state.members.count == 2)
            return try #require(seats.first)
        }

        func send(_ text: String, id: String = "event") async throws -> Object {
            try await rpc(.groupsSend, ["event_id": .string(id),
                "payload": .object(["thread_id": .string("thread"), "text": .string(text)])])
        }

        func wait(_ ready: @MainActor (Object) -> Bool) async throws -> Object {
            for _ in 0..<120 {
                let fields = try await rpc(.groupsState)
                if let status = fields["driver_status"]?.object, ready(status) { return status }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw WorkspaceClientError.invalidResponse
        }

        func pending() async throws -> Object {
            let status = try await wait { $0["pending_actions"]?.array?.isEmpty == false }
            return try #require(status["pending_actions"]?.array?.first?.object)
        }
    }

    @Test func mixedRoomsUseDistinctSeatsAndPersistAcrossSwitches() async throws {
        let f = Fixture()
        f.install()
        defer { f.remove() }
        let peer = try await f.create()
        #expect(peer.memberID != "default")
        #expect(CrossComputerRooms.peerHost(peer) == f.peer)
        let receipt = try await f.send("Hello everyone")
        let replay = try await f.send("Hello everyone")
        #expect(receipt == replay)
        _ = try await f.wait { $0["working"] == .boolean(false) }
        #expect(Set(f.calls) == ["default", peer.memberID])
        #expect(f.calls.count == 2)
        #expect(f.prompts.allSatisfy { !$0.contains("Hello from") })
        let first = try await f.rpc(.groupsLog)
        let decoded = try JSONDecoder().decode(HermesBotModeLogPage.self,
            from: JSONEncoder().encode(JSON.object(first)))
        try decoded.events.forEach(HermesBotModeWireCodec.event)
        #expect(decoded.events.filter { $0.kind == "message.member" }.count == 2)
        let old = f.relay!
        f.current = false
        await #expect(throws: WorkspaceClientError.ownerChanged) { try await f.send("No", id: "stale") }
        old.retire()
        f.current = true
        f.install()
        let restored = try await f.rpc(.groupsLog)
        #expect(first == restored)
        _ = try await f.send("@\(peer.handle) take it", id: "next")
        _ = try await f.wait { $0["working"] == .boolean(false) }
        #expect(f.calls.count == 3)
        #expect(f.calls.last == peer.memberID)
        #expect(f.prompts.last?.contains("Hello from") == true)
        #expect(f.forwarded.isEmpty)
        _ = try await f.rpc(.groupsList)
        #expect(f.forwarded == [.groupsList])
        _ = try await f.rpc(.groupsDisband)
        let list = try await f.rpc(.groupsList)
        #expect(list["rooms"] == .array([]))
    }

    @Test func damagedLocalHistoryNeverRoutesToHermesOrBlocksOtherRooms() async throws {
        let f = Fixture()
        f.install()
        defer { f.remove() }
        try FileManager.default.createDirectory(at: f.url, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: f.url.appendingPathComponent(f.roomID + ".json"))
        await #expect(throws: WorkspaceClientError.conflict) { try await f.send("private") }
        f.roomID = "hosted"
        _ = try await f.rpc(.groupsState)
        #expect(f.forwarded == [.groupsState])
    }

    @Test func keepsHermesRoomLinkAndSingleHostTransport() async throws {
        let f = Fixture()
        f.peerIsOpenClaw = false
        f.install()
        defer { f.remove() }
        #expect(try f.relay.memberSeats([f.candidate], beside: []) == nil)
        _ = try await f.rpc(.groupsCapabilities)
        _ = try await f.rpc(.groupsState)
        _ = try await f.rpc(.groupsSend)
        #expect(f.forwarded == [.groupsCapabilities, .groupsState, .groupsSend])
    }

    /// An OpenClaw computer without the plugin makes group chats of its own bots too, run from this device. So
    /// New chat never tells a person there to install anything for one.
    @Test func aStockOpenClawComputerMakesAGroupChatOfItsOwnBots() async throws {
        let f = Fixture()
        f.homeIsOpenClaw = true
        f.install()
        defer { f.remove() }
        let answer = try await f.rpc(.groupsCapabilities)
        let capabilities = try JSONDecoder().decode(HermesBotModeCapabilities.self, from: JSONEncoder().encode(answer))
        #expect(capabilities.supportsNativeExecution)
        let seats = ["scout", "ember"].map { id in
            HermesBotModeRoomMember(memberID: id, profile: id, handle: id, displayName: id.capitalized,
                                    target: ["kind": .string("local"), "profile": .string(id)])
        }
        let room = try await f.rpc(.groupsCreate, ["members": try CrossComputerRoom.encode(seats), "name": .string("Garden")])
        #expect(room["room"]?.object?["members"]?.array?.count == 2)
        #expect(f.forwarded.isEmpty, "The Gateway was asked for a coordinator it has not got")
    }

    @Test func openClawHomeRetriesOnlyPreDispatchFailuresAndDoesNotResendUncertainWork() async throws {
        let f = Fixture()
        f.homeIsOpenClaw = true
        f.peerIsOpenClaw = false
        f.install()
        defer { f.remove() }
        let peer = try await f.create()
        f.execute = { _, attempt, _, admitted in
            if attempt.generation > 1 { try admitted() }
            throw WorkspaceClientError.outcomeUnknown
        }
        _ = try await f.send("@\(peer.handle) check")
        let failure = try await f.pending()
        #expect(failure["kind"] == .string("retry"))
        let receipt = try await f.rpc(.groupsRetry, failure)
        #expect(receipt["task"]?.object?["execution_generation"] == .integer(2))
        let repeated = try await f.rpc(.groupsRetry, failure)
        #expect(receipt == repeated)
        let unresolved = try await f.pending()
        #expect(unresolved["kind"] == .string("discard"))
        await #expect(throws: WorkspaceClientError.conflict) { try await f.rpc(.groupsRetry, unresolved) }
        _ = try await f.rpc(.groupsDiscard, unresolved)
        #expect(f.calls.count == 2)
        #expect(f.forwarded.isEmpty)
    }

    @Test func exactSessionReceivesDecisionAndInterrupt() async throws {
        let f = Fixture()
        f.install()
        defer { f.remove() }
        let peer = try await f.create()
        var stopped = false
        var answer: DirectHermesServerResponse?
        let connection = CrossComputerRoomTurns()
        f.execute = { _, _, turn, admitted in
            try connection.attach(turn, session: "private")
            defer { connection.detach(turn, session: "private") }
            try admitted()
            turn.interrupt = { stopped = true }
            let command = DirectHermesServerRequest(id: "same-host-id", method: "approval",
                params: ["command": .string("echo test"), "session_id": .string("private"),
                         "choices": .array([.string("once"), .string("always"), .string("deny")])])
            answer = await connection.handler(for: command)?(command)
            return try await turn.wait()
        }
        _ = try await f.send("@\(peer.handle) check")
        let pending = try await f.pending()
        #expect(pending["approval"]?.object?["choices"]?.array?.contains(.string("always")) == false)
        var decision = pending
        decision["choice"] = .string("deny")
        decision["member_id"] = .string("default")
        await #expect(throws: WorkspaceClientError.conflict) { try await f.rpc(.groupsApprove, decision) }
        decision["member_id"] = .string(peer.memberID)
        _ = try await f.rpc(.groupsApprove, decision)
        _ = try await f.wait { $0["pending_actions"] == .array([]) }
        #expect(answer == .result(.object(["choice": .string("deny"), "all": .boolean(false)])))
        _ = try await f.rpc(.groupsStop, ["cancel_id": .string("stop")])
        #expect(stopped)
        let status = try await f.wait { $0["working"] == .boolean(false) }
        #expect(status["pending_actions"] == .array([]))
    }

    @Test func deliveryRejectsOtherSessionsAndGaps() async throws {
        let connection = CrossComputerRoomTurns()
        let turn = CrossComputerRoomTurn(current: { true })
        try connection.attach(turn, session: "exact")
        defer { connection.detach(turn, session: "exact") }
        connection.receive(.init(type: "message.complete", sessionID: "other",
                                 payload: ["text": .string("unrelated")], sequence: 7))
        connection.receive(.init(type: "message.complete", sessionID: "exact",
                                 payload: ["text": .string("shared")], sequence: 1))
        connection.receive(.init(type: "session.info", sessionID: "exact",
                                 payload: ["running": .boolean(false)], sequence: 2))
        #expect(try await turn.wait() == "shared")

        let interrupted = CrossComputerRoomTurn(current: { true })
        try connection.attach(interrupted, session: "second")
        connection.receive(.init(type: "message.complete", sessionID: "second",
                                 payload: ["text": .string("partial")], sequence: 1))
        connection.receive(.init(type: "session.info", sessionID: "second",
                                 payload: ["running": .boolean(false)], sequence: 3))
        await #expect(throws: WorkspaceClientError.outcomeUnknown) { try await interrupted.wait() }
        connection.disconnect()
    }
}
