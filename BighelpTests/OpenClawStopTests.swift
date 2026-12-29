import Foundation
import Testing
@testable import Bighelp

/// Stop, a failed reply and opening a working chat again on an OpenClaw computer, through what a real
/// Gateway answered and broadcast (`Fixtures/OpenClawStop`, played back by `OpenClawRecording`). After
/// each, the same chat must still take a message and show its answer, as on Hermes.
@MainActor
struct OpenClawStopTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    private func slow(_ words: Int) -> String { (0..<words).map { "slow\($0)" }.joined(separator: " ") }

    private func recording(_ name: String) async throws -> OpenClawRecording {
        let recording = try OpenClawRecording(name, folder: "OpenClawStop")
        await recording.play()
        return recording
    }

    /// The Gateway's hello, for the tests that put recorded answers in an order of their own.
    private func hello(_ gateway: OpenClawGateway) throws {
        let methods = ["agents.list", "sessions.list", "chat.history", "chat.send", "chat.abort", "sessions.describe"]
        _ = try gateway.receive(.object([
            "type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": .array([.string("operator.read"), .string("operator.write")])]),
                "features": .object(["methods": .array(methods.map(JSON.string))])])]))
    }

    // MARK: - Stop

    /// Hermes answers Stop the same whether or not a turn ran. The Gateway answers a Stop that finds
    /// nothing with `aborted: false`, which was shown as "The active turn could not be stopped".
    @Test func stopWithNothingRunningIsNoFailure() async throws {
        let recording = try await recording("stop-nothing-running")
        #expect(recording.answers == ["streaming", "interrupted", "streaming"])
        #expect(recording.errors.isEmpty)
        #expect(recording.turnsStarted == 2)
        #expect(recording.working == [true, false, true, false])
        #expect(recording.replies == ["DONE_FIRST [Received, answer]", "AFTER_STOP [Received, answer]"])
    }

    @Test func aSecondStopIsNoFailure() async throws {
        let recording = try await recording("stop-twice")
        #expect(recording.answers == ["streaming", "interrupted", "interrupted", "streaming"])
        #expect(recording.errors.isEmpty)
        #expect(recording.turnsStarted == recording.turnsEnded)
        #expect(recording.replies == ["\(slow(6)) [Received, answer]", "AFTER_STOP [Received, answer]"])
    }

    /// The Gateway answers `/stop` as it answers Stop, with no run of the command's own. The app read
    /// that as a lost receipt: "delivery is unconfirmed", and Send off until the chat was opened again.
    @Test func stopTypedWhileTheBotWorksIsTaken() async throws {
        let recording = try await recording("stop-command-while-busy")
        #expect(recording.answers == ["streaming", "queued", "streaming"])
        #expect(recording.errors.isEmpty)
        #expect(recording.turnsStarted == 2)
        #expect(recording.turnsEnded == 2)
        #expect(recording.completions.first?["status"] == .string("interrupted"))
        #expect(recording.replies == ["\(slow(6)) [Received, answer]", "AFTER_STOP [Received, answer]"])
    }

    @Test func stopTypedWithNothingRunningAnswersInWords() async throws {
        let recording = try await recording("stop-command-while-idle")
        #expect(recording.answers == ["streaming", "Nothing was running.", "streaming"])
        #expect(recording.errors.isEmpty)
        #expect(recording.replies == ["DONE_FIRST [Received, answer]", "AFTER_STOP [Received, answer]"])
    }

    /// The Gateway lets only the device that started a reply stop it. The app said "Hermes refused to
    /// stop this turn (unauthorized). Try again.", and trying again never worked.
    @Test func aReplyAnotherDeviceStartedSaysWhyStopIsRefused() async throws {
        let recording = try await recording("stop-from-another-device")
        let refusal = try #require(recording.errors.first)
        #expect(recording.errors.count == 1)
        #expect(refusal as? DirectHermesError == .rpcRejected(code: 4030))
        let line = "Another device started this reply, and only that device can stop it. A device that manages the Gateway can stop any reply."
        #expect(ChatStopFailure.message(for: refusal) == line)
        // The reply goes on until its own device stops it, and the chat follows it to its end.
        #expect(recording.turnsStarted == 1)
        #expect(recording.working == [true, false])
        #expect(recording.completions.last?["status"] == .string("interrupted"))
        // Hermes' own refusals read as before.
        #expect(ChatStopFailure.message(for: DirectHermesError.rpcRejected(code: 4030, message: .init("forbidden")))
            == "Hermes refused to stop this turn (forbidden). Try again.")
        #expect(ChatStopFailure.message(for: DirectHermesError.rpcRejected(code: -32000, message: .init("busy", openClaw: true)))
            == "OpenClaw refused to stop this turn (busy). Try again.")
    }

    /// Stop pressed while the send is still on its way: the adapter knew no run yet and refused.
    @Test func stopWhileTheSendIsOnItsWayStopsThatReply() async throws {
        var calls: [String] = []
        var release: CheckedContinuation<Void, Never>?
        var sending: CheckedContinuation<Void, Never>?
        let gateway = OpenClawGateway(scope: "fixture") { method, params in
            calls.append(method)
            switch method {
            case "chat.send":
                sending?.resume()
                await withCheckedContinuation { release = $0 }
                return .object(["runId": params["idempotencyKey"] ?? .null, "status": .string("started"), "messageSeq": .integer(1)])
            case "chat.abort":
                return .object(["ok": .boolean(true), "aborted": .boolean(true), "runIds": .array([params["runId"] ?? .null])])
            default: throw DirectHermesError.invalidResponse
            }
        }
        try hello(gateway)
        try gateway.remember(["sessionId": .string("physical"), "key": .string("agent:main:bighelp:chat")], profile: "default").attached = true
        async let sent = gateway.rpc("prompt.submit", ["session_id": .string("physical"), "text": .string("Hello"),
                                                        "submission_id": .string("submission")])
        await withCheckedContinuation { sending = $0 }
        async let stopped = gateway.rpc("session.interrupt", ["session_id": .string("physical")])
        for _ in 0..<20 { await Task.yield() }
        release?.resume()
        #expect(try await sent.object?["status"] == .string("streaming"))
        #expect(try await stopped.object?["status"] == .string("interrupted"))
        #expect(calls == ["chat.send", "chat.abort"])
    }

    /// The Gateway has nothing to stop and lists nothing, but the chat still shows a turn: Stop ends it,
    /// so the chat can take the next message.
    @Test func stopEndsATurnTheGatewayNoLongerRuns() async throws {
        var calls: [String] = []
        var published: [String] = []
        let key = "agent:main:bighelp:chat"
        let gateway = OpenClawGateway(scope: "fixture") { method, _ in
            calls.append(method)
            switch method {
            case "chat.abort": return .object(["ok": .boolean(true), "aborted": .boolean(false), "runIds": .array([])])
            case "sessions.describe":
                return .object(["session": .object(["key": .string(key), "sessionId": .string("physical"),
                    "hasActiveRun": .boolean(false), "activeRunIds": .array([])])])
            default: throw DirectHermesError.invalidResponse
            }
        }
        try hello(gateway)
        gateway.publish = { messages in
            for case .event(let event) in messages {
                published.append(event.type + (event.payload["running"]?.boolean.map { " running=\($0)" } ?? ""))
            }
        }
        let session = try gateway.remember(["sessionId": .string("physical"), "key": .string(key)], profile: "default")
        session.attached = true
        session.acceptedRun = "lost"
        let answer = try await gateway.rpc("session.interrupt", ["session_id": .string("physical")])
        #expect(answer.object?["status"] == .string("interrupted"))
        #expect(calls == ["chat.abort", "sessions.describe"])
        #expect(published == ["message.complete", "session.info running=false"])
        #expect(!session.running)
    }

    // MARK: - A reply the provider fails

    /// Hermes ends a failed turn with `status: "error"`, its account of the failure as the reply and an
    /// `error_surface`. The adapter said `status: "failed"`, which the app does not read as a failed
    /// turn: no card, no words, and Send off until the chat was opened again.
    @Test func aRejectedKeyIsAFailedTurnWithItsWayOut() async throws {
        let recording = try await recording("fail-auth")
        #expect(recording.answers == ["streaming"])
        #expect(recording.events == ["message.start", "message.complete", "session.info"])
        let payload = try #require(recording.completions.first)
        let failure = try #require(ChatTurnFailure(completePayload: payload))
        #expect(failure.code == "auth")
        #expect(failure.layer == "auth")
        #expect(!failure.retryable)
        #expect(ChatTurnFailurePresentation.resolve(failure, canResend: true, now: .now)?.kind == .signIn)
        // The turn the app's client waits on is the one that failed: it settles the send, Send stays on.
        #expect(recording.projection.failedTurnID == recording.projection.turnID)
        #expect(!recording.projection.running)
        #expect(recording.replies == [
            "The model provider rejected your API key. Check or replace the key OpenClaw uses. [Received, answer]"])
    }

    @Test func aRateLimitSaysWhenItLifts() async throws {
        let recording = try await recording("fail-rate-limit")
        let payload = try #require(recording.completions.first)
        let failure = try #require(ChatTurnFailure(completePayload: payload))
        #expect(failure.code == "rate_limit")
        #expect(failure.retryable)
        let reset = try #require(failure.resetsAt)
        let card = try #require(ChatTurnFailurePresentation.resolve(failure, canResend: true,
                                                                    now: reset.addingTimeInterval(-90)))
        #expect(card.kind == .limit)
        #expect(card.fixes == [.tryAgainAt(reset), .useAnotherModel])
        #expect(recording.replies.count == 1)
    }

    /// The Gateway tries a failing provider again for about a minute first. The chat works all that time.
    @Test func aProviderThatKeepsFailingEndsAsATurnToTryAgain() async throws {
        let recording = try await recording("fail-server-error")
        #expect(recording.turnsStarted == 1)
        #expect(recording.working == [true, false])
        let payload = try #require(recording.completions.first)
        let failure = try #require(ChatTurnFailure(completePayload: payload))
        #expect(failure.code == "server_error")
        let card = try #require(ChatTurnFailurePresentation.resolve(failure, canResend: true, now: .now))
        #expect(card.kind == .busy)
        #expect(card.fixes == [.tryAgain])
        #expect(recording.replies.count == 1)
        #expect(recording.replies.first?.hasPrefix("⚠️ The AI service is having trouble.") == true)
    }

    @Test func aChatTooLongForTheModelOffersANewChat() async throws {
        let recording = try await recording("fail-context")
        let payload = try #require(recording.completions.first)
        let failure = try #require(ChatTurnFailure(completePayload: payload))
        #expect(failure.code == "context_overflow")
        let card = try #require(ChatTurnFailurePresentation.resolve(failure, canResend: true, now: .now))
        #expect(card.kind == .tooLong)
        #expect(card.fixes == [.startNewChat])
    }

    /// The Gateway saves a failed reply's account as a row of its own kind, which the app's history has
    /// no place for: the chat opened again showed the question and nothing after it.
    @Test func aFailedReplyStaysExplainedWhenTheChatIsReadAgain() async throws {
        let recording = try await recording("failed-history")
        let rows = try #require(recording.results.first?["messages"]?.array)
        #expect(rows.map { $0.object?["role"]?.string } == ["user", "assistant"])
        #expect(rows.last?.object?["content"]
            == .string("The model provider rejected your API key. Check or replace the key OpenClaw uses."))
    }

    /// A restarted Gateway takes no message in its first seconds and says to ask again. That was read
    /// as a lost receipt: "may have been accepted", for a message the Gateway had refused.
    @Test func aMessageSentWhileTheGatewayStartsGoesOnceItIsUp() async throws {
        var sends = 0
        let key = "agent:main:bighelp:chat"
        var gateway: OpenClawGateway?
        let made = OpenClawGateway(scope: "fixture") { method, params in
            guard method == "chat.send", let gateway else { throw DirectHermesError.invalidResponse }
            sends += 1
            guard sends > 2 else {
                // What a real Gateway answered 1.1 s after it began to listen again.
                let refusal = try gateway.receive(.object(["type": .string("res"), "id": .string("recorded"), "ok": .boolean(false),
                    "error": .object(["code": .string("UNAVAILABLE"), "message": .string("chat.send unavailable during gateway startup"),
                        "retryable": .boolean(true), "retryAfterMs": .integer(500),
                        "details": .object(["reason": .string("startup-sidecars"), "method": .string("chat.send")])])]))
                guard case .failure(_, let code, _, let message) = refusal.first else { throw DirectHermesError.invalidResponse }
                throw DirectHermesError.rpcRejected(code: code, message: message)
            }
            return .object(["runId": params["idempotencyKey"] ?? .null, "status": .string("started"), "messageSeq": .integer(1)])
        }
        gateway = made
        made.startupWait = .milliseconds(1)
        try hello(made)
        try made.remember(["sessionId": .string("physical"), "key": .string(key)], profile: "default").attached = true
        let answer = try await made.rpc("prompt.submit", ["session_id": .string("physical"), "text": .string("Hello"),
                                                           "submission_id": .string("submission")])
        #expect(answer.object?["status"] == .string("streaming"))
        #expect(sends == 3)
        // A Gateway that never comes up refuses for good, with Hermes' code for "busy, not sent": the
        // app's client puts the words back in the box (`isProvenInputRejection`).
        sends = -100
        await #expect(throws: DirectHermesError.rpcRejected(code: 4009)) {
            try await made.rpc("prompt.submit", ["session_id": .string("physical"), "text": .string("Hello again"),
                                                  "submission_id": .string("second")])
        }
    }

    /// New chat in those same seconds. It was refused with the Gateway's own words, and nothing was made.
    @Test func aNewChatWhileTheGatewayStartsIsMadeOnceItIsUp() async throws {
        let scripted = try OpenClawScriptedGateway(methods: ["sessions.create"])
        scripted.gateway.startupWait = .milliseconds(1)
        var refusals = 3
        scripted.answer = { [unowned scripted] method, params in
            guard method == "sessions.create" else { throw DirectHermesError.invalidResponse }
            refusals -= 1
            guard refusals < 0 else {
                // Recorded from a real Gateway the moment it took connections again.
                throw try scripted.refusal(#"{"code":"UNAVAILABLE","message":"sessions.create unavailable during gateway startup","retryable":true,"retryAfterMs":500,"details":{"reason":"startup-sidecars","method":"sessions.create"}}"#)
            }
            return .object(["ok": .boolean(true), "key": params["key"] ?? .null, "sessionId": .string("fresh"),
                            "entry": .object(["sessionId": .string("fresh")]), "runStarted": .boolean(false)])
        }
        let intent = UUID().uuidString.lowercased()
        let made = try await scripted.gateway.rpc("session.create", ["profile": .string("default"), "idempotency_key": .string(intent)])
        #expect(made.object?["session_id"] == .string("fresh"))
        let asked = scripted.calls.filter { $0.method == "sessions.create" }.map(\.params)
        // The Gateway makes one chat for one key, however often it is asked.
        #expect(asked.count == 4 && asked.allSatisfy { $0 == asked[0] })
        #expect(asked[0]["idempotencyKey"] == .string(intent) && asked[0]["key"] == .string("agent:main:bighelp:" + intent))
        refusals = 100
        await #expect(throws: DirectHermesError.rpcRejected(code: 4009)) {
            try await scripted.gateway.rpc("session.create", ["profile": .string("default"), "idempotency_key": .string(UUID().uuidString)])
        }
    }

    // MARK: - Opening a working chat on a new socket

    /// Hermes resumes a running turn: the snapshot says it runs, and nothing starts it a second time.
    /// The adapter started the turn again with the reply's next frame, and no longer knew the message
    /// waiting behind it, so the chat read idle before that message was answered.
    @Test func comingBackToAWorkingChatStartsNoSecondTurn() async throws {
        let recording = try await recording("rejoin-working")
        // What the new socket's adapter sent the app, from the moment the chat was open again.
        #expect(recording.events == ["message.delta", "message.complete", "session.info", "message.start",
                                     "message.delta", "message.complete", "session.info"])
        #expect(recording.turnsStarted == 1)
        #expect(recording.turnsEnded == 2)
        #expect(recording.working == [true, false])
        #expect(recording.replies == ["\(slow(30)) [Received, answer]", "QUEUED_OK [Received, answer]"])
        #expect(recording.gateway.sessions.values.allSatisfy { !$0.running && $0.waiting.isEmpty })
    }

    /// Hermes' Stop clears its queue. After coming back the adapter stopped only the reply, and the
    /// message that waited behind it ran on.
    @Test func stopAfterComingBackAlsoTakesBackTheWaitingMessage() async throws {
        let recording = try await recording("rejoin-then-stop")
        #expect(recording.answers.suffix(2) == ["interrupted", "streaming"])
        #expect(recording.errors.isEmpty)
        #expect(recording.turnsStarted == 1)
        #expect(recording.working == [true, false, true, false])
        #expect(recording.replies.count == 2)
        #expect(recording.replies.last == "AFTER_STOP [Received, answer]")
        #expect(recording.gateway.sessions.values.allSatisfy { !$0.running && $0.waiting.isEmpty })
    }

    /// Stop as soon as the chat is open again, during a tool: no frame has named the working run yet.
    @Test func stopRightAfterComingBackEndsTheTurnTheSnapshotOpened() async throws {
        let recording = try await recording("rejoin-before-a-frame-then-stop")
        #expect(recording.answers.suffix(2) == ["interrupted", "streaming"])
        #expect(recording.events.prefix(2) == ["message.complete", "session.info"])
        #expect(recording.completions.first?["status"] == .string("interrupted"))
        #expect(recording.turnsStarted == 1)
        #expect(recording.working == [true, false, true, false])
        #expect(recording.replies == ["AFTER_STOP [Received, answer]"])
    }

    // MARK: - What the Gateway lists against what this socket saw

    /// A list or describe reply can still name a run as active for a moment after its end reached this
    /// socket. Nothing ends it here a second time, so the chat stayed working for good.
    @Test func aRowReadWhileTheReplyEndedDoesNotKeepTheChatWorking() async throws {
        let recording = try await recording("stop-nothing-running")
        let session = try #require(recording.gateway.sessions.values.first)
        let run = try #require(recording.runs.last)
        #expect(!session.running)
        var late = session.row
        late["key"] = .string(session.key)
        late["hasActiveRun"] = .boolean(true)
        late["activeRunIds"] = .array([.string(run)])
        try recording.gateway.remember(late, profile: "default")
        #expect(!session.running)
        #expect(session.summary["is_active"] == .boolean(false))
        // A run this socket has not seen end is still the Gateway's to report.
        late["activeRunIds"] = .array([.string(run), .string("a-run-started-elsewhere")])
        try recording.gateway.remember(late, profile: "default")
        #expect(session.running)
    }

    /// The reply ends while the chat is being opened: its last frame arrives before the row that still
    /// calls it active. The chat was not open yet, so that frame was dropped and the run never ended here.
    @Test func aReplyThatEndsWhileTheChatOpensIsSeenEnding() async throws {
        let recorded = try OpenClawRecording("stop-nothing-running", folder: "OpenClawStop")
        let final = try #require(recorded.frames.first { $0["payload"]?.object?["state"] == .string("final") })
        let run = try #require(final["payload"]?.object?["runId"]?.string)
        let key = try #require(final["payload"]?.object?["sessionKey"]?.string)
        var gateway: OpenClawGateway?
        var published: [String] = []
        let made = OpenClawGateway(scope: "fixture") { method, _ in
            guard method == "sessions.describe", let gateway else { throw DirectHermesError.invalidResponse }
            // The Gateway broadcasts the end, then answers with a row it computed a moment earlier.
            for case .event(let event) in try gateway.receive(.object(final)) { published.append(event.type) }
            return .object(["session": .object(["key": .string(key), "sessionId": .string("physical"),
                "hasActiveRun": .boolean(true), "activeRunIds": .array([.string(run)])])])
        }
        gateway = made
        try hello(made)
        let session = try made.remember(["sessionId": .string("physical"), "key": .string(key),
            "hasActiveRun": .boolean(true), "activeRunIds": .array([.string(run)])], profile: "default")
        let snapshot = try await made.rpc("session.resume", ["session_id": .string("physical"), "profile": .string("default"),
                                                               "omit_messages": .boolean(true)])
        #expect(snapshot.object?["running"] == .boolean(false))
        #expect(!session.running)
        #expect(!published.contains("message.start"))
        #expect(session.waiting.isEmpty)
    }

    /// The same moment with a message waiting behind the reply: the chat opens working, and the turn the
    /// snapshot shows is that message's to take.
    @Test func aMessageWaitingBehindAReplyThatEndsWhileTheChatOpensHasTheTurn() async throws {
        let recorded = try OpenClawRecording("rejoin-working", folder: "OpenClawStop")
        let final = try #require(recorded.frames.first { $0["payload"]?.object?["state"] == .string("final") })
        let run = try #require(final["payload"]?.object?["runId"]?.string)
        let key = try #require(final["payload"]?.object?["sessionKey"]?.string)
        let waiting = try #require(recorded.runs.last)
        var gateway: OpenClawGateway?
        var published: [String] = []
        let made = OpenClawGateway(scope: "fixture") { method, _ in
            guard method == "sessions.describe", let gateway else { throw DirectHermesError.invalidResponse }
            for case .event(let event) in try gateway.receive(.object(final)) { published.append(event.type) }
            return .object(["session": .object(["key": .string(key), "sessionId": .string("physical"),
                "hasActiveRun": .boolean(true), "activeRunIds": .array([.string(waiting), .string(run)])])])
        }
        gateway = made
        try hello(made)
        let session = try made.remember(["sessionId": .string("physical"), "key": .string(key)], profile: "default")
        let snapshot = try await made.rpc("session.resume", ["session_id": .string("physical"), "profile": .string("default"),
                                                               "omit_messages": .boolean(true)])
        session.announcedCheck?.cancel()
        #expect(snapshot.object?["running"] == .boolean(true))
        #expect(!published.contains("message.start"))
        #expect(session.waiting == [waiting])
        #expect(session.announced)
    }
}
