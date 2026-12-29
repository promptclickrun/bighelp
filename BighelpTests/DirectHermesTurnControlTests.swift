import Foundation
import Testing
@testable import Bighelp

/// Steer and Stop while a turn runs (#1133, #1135). Hermes v1's gateway fences both on the
/// running turn's `execution_generation`; older hosts refuse any key they don't know.
@MainActor
struct DirectHermesTurnControlTests {
    @Test func steerOnHermesV1NamesTheRunningTurn() async throws {
        let root = Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let rpc = DirectTestRPC()
        rpc.handler = Self.hermesV1Gateway(running: 1)
        let client = try Self.client(rpc, root: root)
        defer { client.suspend() }
        client.receive(Self.v1Event("message.start", generation: 1, sequence: 1))

        let outcome = try await client.sendMidSession(message: "Also check the second store", attachments: [],
            conversationID: client.conversationID, behavior: .steer, onDraft: { _ in })

        #expect(outcome == .accepted)
        let steer = try #require(rpc.requests.last { $0.method == "session.steer" })
        #expect(steer.params["execution_generation"]?.integer == 1)
        #expect(steer.params["text"]?.string == "Also check the second store")
        #expect(client.journal.unresolved.isEmpty)
        #expect(!client.needsRecovery)
    }

    @Test func stopOnHermesV1NamesTheRunningTurnAndTakesItsHandle() async throws {
        let root = Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let rpc = DirectTestRPC()
        rpc.handler = Self.hermesV1Gateway(running: 2)
        let client = try Self.client(rpc, root: root)
        defer { client.suspend() }
        client.receive(Self.v1Event("message.start", generation: 1, sequence: 1))
        client.receive(Self.v1Event("message.complete", generation: 1, sequence: 2))
        client.receive(Self.v1Event("message.start", generation: 2, sequence: 3))
        // A late frame of the earlier turn never moves the fence back.
        client.receive(Self.v1Event("session.usage", generation: 1, sequence: 4))

        try await client.stop(conversationID: client.conversationID)

        let stop = try #require(rpc.requests.last { $0.method == "session.interrupt" })
        #expect(stop.params["execution_generation"]?.integer == 2)
        #expect(client.status == "Stop requested")
    }

    @Test func stopAfterReopeningARunningChatUsesTheSnapshotsTurn() async throws {
        let root = Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let rpc = DirectTestRPC()
        rpc.handler = Self.hermesV1Gateway(running: 7)
        let client = try Self.client(rpc, root: root)
        defer { client.suspend() }
        client.applySnapshot(.object([
            "session_id": .string("runtime"), "stored_session_id": .string("saved"),
            "running": .boolean(true), "execution_generation": .integer(7), "info": .object([:]),
            "messages": .array([]),
        ]), epoch: "epoch")

        try await client.stop(conversationID: client.conversationID)

        #expect(rpc.requests.last { $0.method == "session.interrupt" }?.params["execution_generation"]?.integer == 7)
    }

    @Test func aNewRuntimeForgetsTheOldRuntimesTurn() async throws {
        let root = Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let rpc = DirectTestRPC()
        rpc.result = .object(["status": .string("interrupted")])
        let client = try Self.client(rpc, root: root)
        defer { client.suspend() }
        client.receive(Self.v1Event("message.start", generation: 4, sequence: 1))
        try client.adoptStandaloneRuntimeID("runtime-2")

        try await client.stop(conversationID: client.conversationID)

        #expect(rpc.requests.last { $0.method == "session.interrupt" }?.params["execution_generation"] == nil)
    }

    @Test func olderHostsGetTheSameSteerAndStopAsBefore() async throws {
        let root = Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let rpc = DirectTestRPC()
        rpc.handler = { method, params in
            // Older hosts refuse any key they don't know (4000).
            guard Set(params.keys).isSubset(of: ["session_id", "profile", "text"]) else {
                throw DirectHermesError.rpcRejected(code: 4000)
            }
            return .object(["status": .string(method == "session.interrupt" ? "interrupted" : "queued")])
        }
        let client = try Self.client(rpc, root: root)
        defer { client.suspend() }
        client.receive(.init(type: "message.start", sessionID: "runtime", payload: [:], sequence: 1))
        // A group task's payload on an older host names a generation of its own.
        client.receive(.init(type: "turn.deferred", sessionID: "runtime",
                             payload: ["execution_generation": .integer(3)], sequence: 2))

        _ = try await client.sendMidSession(message: "Shorter please", attachments: [],
            conversationID: client.conversationID, behavior: .steer, onDraft: { _ in })
        try await client.stop(conversationID: client.conversationID)

        #expect(rpc.requests.map(\.method) == ["session.steer", "session.interrupt"])
    }

    /// Hermes v1 can carry on after it accepts Stop: a steer still waiting for the turn runs on in
    /// the same turn. Stop comes back after a moment, and pressing it again ends the work.
    @Test(.timeLimit(.minutes(1)))
    func stopComesBackWhenHermesCarriesOnAfterIt() async throws {
        let root = Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let rpc = DirectTestRPC()
        rpc.handler = Self.hermesV1Gateway(running: 1)
        let client = try Self.client(rpc, root: root)
        defer { client.suspend() }
        let model = ChatModel(conversationID: client.conversationID, client: client, initialItems: [])
        client.model = model
        model.stopAgainAfter = .milliseconds(100)
        client.receive(Self.v1Event("message.start", generation: 1, sequence: 1))
        model.isSending = true

        await model.stop()
        #expect(model.isStopping)
        #expect(model.failureMessage == nil)
        for _ in 0..<100 where model.isStopping { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.isStopping)
        #expect(model.canStop)

        await model.stop()
        #expect(rpc.requests.filter { $0.method == "session.interrupt" }.count == 2)
    }

    @Test func aStopHermesDidNotAcceptStillFails() async throws {
        let root = Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let rpc = DirectTestRPC()
        rpc.result = .object(["status": .string("not_interrupted")])
        let client = try Self.client(rpc, root: root)
        defer { client.suspend() }

        await #expect(throws: DirectHermesError.invalidResponse) {
            try await client.stop(conversationID: client.conversationID)
        }
    }

    @Test(arguments: [
        (DirectHermesError.rpcRejected(code: 4001, message: .init("stale_generation")),
         "Hermes refused to stop this turn (stale_generation). Try again."),
        (DirectHermesError.rpcRejected(code: -32000, message: .init("busy", openClaw: true)),
         "OpenClaw refused to stop this turn (busy). Try again."),
        // OpenClaw's adapter words a Stop that only another device can make: no "Try again".
        (DirectHermesError.rpcRejected(code: 4030, message: .init("Only that device can stop it.", openClaw: true)),
         "Only that device can stop it."),
        (DirectHermesError.disconnected(outcomeUnknown: true),
         "Stop didn't reach the computer: the connection dropped. Try again."),
        (DirectHermesError.invalidResponse,
         "The computer answered Stop in a way Bighelp doesn't recognize. Try again."),
    ])
    func aFailedStopSaysWhatWentWrong(error: DirectHermesError, line: String) {
        #expect(ChatStopFailure.message(for: error) == line)
    }

    // MARK: - Fixture

    private static func root() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    }

    private static func client(_ rpc: DirectTestRPC, root: URL) throws -> DirectHermesConversationClient {
        try DirectHermesConversationClient(rpc: rpc, hostIdentity: "host", profile: "default", runtimeID: "runtime",
            storedID: "saved", title: "Chat", epoch: "epoch", drafts: DirectHermesDraftStore(root: root))
    }

    /// An event as Hermes v1 sends it: the turn's generation is on the envelope, not in the payload.
    private static func v1Event(_ type: String, generation: Int, sequence: Int) -> DirectHermesEvent {
        let parameters: [String: BighelpJSONValue] = [
            "type": .string(type), "session_id": .string("runtime"), "seq": .integer(sequence),
            "execution_generation": .integer(generation), "authority_epoch": .integer(1),
            "admission_id": .string("admission-\(generation)"), "payload": .object([:]),
        ]
        return .init(type: type, sessionID: "runtime", payload: [:], sequence: sequence, parameters: parameters)
    }

    /// Answers `session.steer` and `session.interrupt` exactly as a stock Hermes v1.0 gateway did
    /// on a running turn: without the generation, `invalid_params` and `stale_generation`.
    private static func hermesV1Gateway(
        running generation: Int
    ) -> @MainActor (String, [String: BighelpJSONValue]) async throws -> BighelpJSONValue {
        { method, params in
            switch method {
            case "session.steer":
                guard Set(params.keys).isSubset(of: ["session_id", "profile", "text", "execution_generation"]),
                      let sent = params["execution_generation"]?.integer else {
                    throw DirectHermesError.rpcRejected(code: 4001, message: .init("invalid_params"))
                }
                guard sent == generation else {
                    throw DirectHermesError.rpcRejected(code: 4001, message: .init("stale_generation"))
                }
                return .object(["status": .string("queued"), "text": params["text"] ?? .null,
                                "execution_generation": .integer(generation), "authority_epoch": .integer(1)])
            case "session.interrupt":
                guard params["execution_generation"]?.integer == generation else {
                    throw DirectHermesError.rpcRejected(code: 4001, message: .init("stale_generation"))
                }
                return .object([
                    "ref": .object(["profile_id": .string("/hermes/profile"), "session_id": .string("runtime")]),
                    "instance_id": .string("instance"), "authority_epoch": .integer(1), "revision": .integer(0),
                    "execution_generation": .integer(generation), "execution_state": .string("running"),
                ])
            default:
                throw DirectHermesError.invalidResponse
            }
        }
    }
}
