import Foundation
import Testing
@testable import Bighelp

/// A chat with a worktree of its own on an OpenClaw computer, once OpenClaw removed that worktree (it does
/// after a week without use). Rows, refusals, the failed run and the restored record were recorded from
/// OpenClaw 2026.12.22; folders are made-up paths.
@MainActor
struct OpenClawWorktreeChatTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    static let key = "agent:main:bighelp:9e89f315-5080-43ff-b2a5-ce4ae5348c1a"
    static let id = "2b849843-e021-4cc6-9853-ee8feffe9c70"
    static let tree = "4117379d-9724-4f28-8d65-2c8f047b4352"
    static let restored = #"{"id":"4117379d-9724-4f28-8d65-2c8f047b4352","name":"fix-pears","repoFingerprint":"4a8d58f450b63a47","repoRoot":"/home/sample/orchard","path":"/home/sample/state/worktrees/4a8d58f450b63a47/fix-pears","branch":"openclaw/fix-pears","baseRef":"HEAD","ownerKind":"session","ownerId":"agent:main:bighelp:9e89f315-5080-43ff-b2a5-ce4ae5348c1a","snapshotRef":"refs/openclaw/snapshots/4117379d-9724-4f28-8d65-2c8f047b4352","createdAt":1798522928127,"lastActiveAt":1798522944962}"#
    static let noProfile = #"{"code":"FORBIDDEN","message":"Session-scoped access requires a verified user profile."}"#
    static let noSnapshot = #"{"code":"UNAVAILABLE","message":"Workspace restore failed (snapshot-invalid): Error: Worktree snapshot is missing or invalid; restore the source repository snapshot before retrying. Check the source repository, available disk space, and conflicting checkouts, then retry Restore or start a new conversation.","details":{"restoreReason":"snapshot-invalid"},"retryable":false}"#
    /// The sentence each run in such a chat ends with. It names a control that Bighelp doesn't have.
    static let failed = #"{"type":"event","event":"chat","payload":{"runId":"run","sessionKey":"agent:main:bighelp:9e89f315-5080-43ff-b2a5-ce4ae5348c1a","agentId":"main","seq":4,"state":"error","errorMessage":"Session \"Fix the pears\": its worktree was removed. Agents can't restore it. Its creator or an admin can open that session and choose Restore workspace (admins: Settings > Worktrees), or start a new session."}}"#
    static let removed = "This chat's worktree was removed. OpenClaw does that after a week without use, and keeps the changes for 30 days. "
    static let whoCan = removed + "Someone who manages this computer can open the chat in OpenClaw's Control UI and choose Restore workspace. A new chat works too"

    /// A Gateway with this one chat. Its row says `state` until a restore, which only a management pairing may make.
    private func gateway(_ state: String?, manages: Bool, restore: String = restored) throws -> OpenClawScriptedGateway {
        let scripted = try OpenClawScriptedGateway(
            methods: ["sessions.describe", "chat.send", "worktrees.restore"],
            scopes: ["operator.read", "operator.write", "operator.approvals", "operator.questions"] + (manages ? ["operator.admin"] : []))
        var state = state
        func row() -> Object {
            var row: Object = ["key": .string(Self.key), "sessionId": .string(Self.id), "agentId": .string("main"),
                "kind": .string("direct"), "label": .string("Fix the pears"), "projectId": .string("orchard"),
                "workspaceDir": .string("/home/sample/state/worktrees/4a8d58f450b63a47/fix-pears"),
                "worktree": .object(["id": .string(Self.tree), "branch": .string("openclaw/fix-pears"),
                    "repoRoot": .string("/home/sample/orchard"), "canonicalWorkspaceDir": .string("/home/sample/orchard")])]
            row["worktreeState"] = state.map(JSON.string)
            return row
        }
        scripted.answer = { [unowned scripted] method, params in
            switch method {
            case "sessions.describe": return .object(["session": .object(row())])
            case "worktrees.restore":
                guard manages else { throw try scripted.refusal(Self.noProfile) }
                guard params["id"] == .string(Self.tree), restore == Self.restored else { throw try scripted.refusal(restore) }
                state = "ready"
                return try OpenClawScriptedGateway.json(restore)
            case "chat.send":
                return .object(["runId": params["idempotencyKey"] ?? .null, "status": .string("started"), "messageSeq": .integer(3)])
            default: throw DirectHermesError.invalidResponse
            }
        }
        // As the app last saw it: before the worktree was removed.
        var known = row()
        known["worktreeState"] = .string("ready")
        try scripted.gateway.remember(known, profile: "default").attached = true
        return scripted
    }

    private func send(_ text: String, _ scripted: OpenClawScriptedGateway) async throws -> JSON {
        try await scripted.gateway.rpc("prompt.submit", ["session_id": .string(Self.id), "text": .string(text),
                                                          "submission_id": .string(UUID().uuidString.lowercased())])
    }

    private func refusal(_ scripted: OpenClawScriptedGateway) async throws -> DirectHermesError {
        let error = try #require(await #expect(throws: DirectHermesError.self) { try await send("Go on", scripted) })
        // Never sent, and refused with a code that says so: the app's client puts the words back in the
        // message box (`isProvenInputRejection`).
        #expect(!scripted.methods.contains("chat.send"))
        #expect(error == .rpcRejected(code: 4030))
        return error
    }

    @Test func managementBringsTheWorktreeBackBeforeTheMessageGoes() async throws {
        let scripted = try gateway("removed-snapshot", manages: true)
        #expect(try await send("Go on", scripted).object?["status"] == .string("streaming"))
        #expect(scripted.methods == ["sessions.describe", "worktrees.restore", "chat.send"])
        let asked = scripted.calls.first { $0.method == "worktrees.restore" }?.params
        #expect(asked == ["id": .string(Self.tree), "sessionKey": .string(Self.key)])
        #expect(OpenClawGateway.secondsToAnswer("worktrees.restore") == 300 && OpenClawGateway.expiresAlone("worktrees.restore"))
    }

    @Test func anOrdinaryPairingKeepsTheMessageAndSaysWhoCan() async throws {
        let scripted = try gateway("removed-snapshot", manages: false)
        #expect(HermesRefusalMessage.refusal(in: try await refusal(scripted))?.text == Self.whoCan)
        // The Gateway would only refuse it.
        #expect(!scripted.methods.contains("worktrees.restore"))
        // A command such as /status needs no folder.
        #expect(try await send("/status", scripted).object?["status"] == .string("streaming"))
    }

    @Test(arguments: ["removed-fresh", "unavailable"], [true, false])
    func aWorktreeWithNoCopyIsNeverSwappedForAFreshOne(state: String, manages: Bool) async throws {
        let scripted = try gateway(state, manages: manages)
        #expect(HermesRefusalMessage.refusal(in: try await refusal(scripted))?.text == "This chat's worktree was removed, and its "
            + "changes can't be brought back. Start a new chat to go on with the project")
        #expect(!scripted.methods.contains("worktrees.restore"))
    }

    @Test func aRestoreThatFailsKeepsTheMessage() async throws {
        let scripted = try gateway("removed-snapshot", manages: true, restore: Self.noSnapshot)
        #expect(HermesRefusalMessage.refusal(in: try await refusal(scripted))?.text == "This chat's worktree was removed and "
            + "could not be brought back. Check the project's folder and the free space on the computer, or start a new chat")
        let slow = try gateway("removed-snapshot", manages: true)
        let answer = slow.answer
        slow.answer = { method, params in
            if method == "worktrees.restore" { throw DirectHermesError.timedOut(outcomeUnknown: true) }
            return try answer(method, params)
        }
        #expect(HermesRefusalMessage.refusal(in: try await refusal(slow))?.text == "This chat's worktree is not back yet, so "
            + "nothing was sent. Send it again in a moment")
    }

    /// Ready, or a Gateway too old or too busy to say: the message goes as always.
    @Test(arguments: ["ready", nil]) func aChatWithItsWorktreeSendsAsAlways(state: String?) async throws {
        let scripted = try gateway(state, manages: false)
        #expect(try await send("Go on", scripted).object?["status"] == .string("streaming"))
        #expect(scripted.methods == ["sessions.describe", "chat.send"])
        // The next message steers or waits its turn: a worktree at work is never removed.
        #expect(try await send("And the plums", scripted).object?["status"] == .string("queued"))
        #expect(scripted.methods == ["sessions.describe", "chat.send", "chat.send"])
    }

    /// Removed in the moment between, or for a run another device started: the run's own failure.
    @Test(arguments: [false, true]) func aRunThatLostItsWorktreeEndsInBighelpsWords(manages: Bool) async throws {
        let scripted = try gateway("ready", manages: manages)
        #expect(try scripted.events(Self.failed).isEmpty)
        for _ in 0..<200 where scripted.published.isEmpty { await Task.yield() }
        #expect(scripted.methods == ["sessions.describe"])
        let events = scripted.published.compactMap { if case .event(let event) = $0 { event } else { nil } }
        let end = try #require(events.first { $0.type == "message.complete" }?.payload)
        #expect(end["status"] == .string("error"))
        let words = (manages ? Self.removed + "Send the message again, and Bighelp brings the worktree back first" : Self.whoCan) + "."
        #expect(end["text"] == .string(words) && end["error"] == .string(words))
    }
}
