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

}
