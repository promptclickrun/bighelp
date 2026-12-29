import Foundation
import Testing
@testable import Bighelp

/// What a chat on an OpenClaw computer shows and keeps: long answers and cards read again, a file the bot
/// sends, the steps under an answer, its title, its context meter, compaction and the commands around it,
/// through what a real Gateway answered and broadcast (`Fixtures/OpenClawChat`, played back by
/// `OpenClawRecording`). Each must come out as it does on a Hermes computer.
@MainActor
struct OpenClawChatKeepsTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    private func recording(_ name: String, ordered: Bool = true, meter: Duration? = nil) async throws -> OpenClawRecording {
        let recording = try OpenClawRecording(name, folder: "OpenClawChat", ordered: ordered, meter: meter)
        await recording.play()
        return recording
    }

    /// The scripted model's long answer: `word00000 word00001 …`, cut at a number of characters.
    private func words(_ characters: Int) -> String {
        String((0...(characters / 10)).map { "word" + String(format: "%05d", $0) }.joined(separator: " ").prefix(characters))
    }

    private func history(_ recording: OpenClawRecording) async throws -> [Object] {
        let id = try #require(recording.session?.id)
        let answer = try await recording.gateway.rpc("session.history", ["session_id": .string(id)])
        return (answer.object?["messages"]?.array ?? []).compactMap(\.object)
    }

    private func text(_ rows: [Object], role: String) -> [String] {
        rows.filter { $0["role"] == .string(role) }.compactMap { $0["content"]?.string }
    }

    private func cards(_ text: String) -> [ChatCardMessageProjection.Segment] {
        ChatCardMessageProjection(source: text, role: .assistant).segments.filter {
            if case .markdown = $0 { false } else { true }
        }
    }

    // MARK: - Read again

    /// The Gateway cuts every message it lists at 8,000 characters unless the request names a limit. A
    /// 60,000-character answer came back as 8,018, ending in "...(truncated)...".
    @Test func aLongAnswerIsWholeWhenTheChatIsReadAgain() async throws {
        let recording = try await recording("long-answer", ordered: false)
        let answers = text(try await history(recording), role: "assistant")
        #expect(answers.map(\.count) == [60_000])
        #expect(answers.first == words(60_000))
    }

    /// A card is its JSON in the answer's text. Cut at 8,000 characters its fence never closes, and the chat
    /// showed the "card unavailable" row where the card had been.
    @Test func aBigCardDrawsLiveAndWhenTheChatIsReadAgain() async throws {
        let recording = try await recording("card-20k", ordered: false)
        let live = try #require(recording.completions.last?["text"]?.string)
        #expect(live.utf8.count > 20_000)
        guard case .card(let shown)? = cards(live).first else {
            Issue.record("The live answer drew no card: \(cards(live))")
            return
        }
        let reread = try #require(text(try await history(recording), role: "assistant").last)
        #expect(reread == live)
        #expect(cards(reread) == [.card(shown)])
    }

    /// One message of 200,000 characters is no part of a history page at all: the Gateway lists a reference
    /// to it ("[chat.history omitted: message too large]") and gives the message itself when asked.
    @Test func anAnswerTooBigForAHistoryPageIsFetchedWhole() async throws {
        let recording = try await recording("oversized", ordered: false)
        let answers = text(try await history(recording), role: "assistant")
        #expect(answers.map(\.count) == [200_000])
        #expect(answers.first == words(200_000))
        #expect(recording.unasked.isEmpty)
    }

    /// When the Gateway can no longer give the message, what it listed stays: its own words that the
    /// message was left out. (The recorded page, with the recorded answer for a message that is gone.)
    @Test func anAnswerTheGatewayNoLongerHasKeepsItsNote() async throws {
        let recorded = try OpenClawRecording("oversized", folder: "OpenClawChat", ordered: false)
        let id = try #require(recorded.session?.id), key = try #require(recorded.session?.key)
        let gateway = OpenClawGateway(scope: "test") { method, params in
            if method == "chat.message.get" { return .object(["ok": .boolean(false), "unavailableReason": .string("not_found")]) }
            return try await recorded.gateway.call(method, params)
        }
        _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": .array([.string("operator.read")])]),
                "features": .object(["methods": .array(["agents.list", "sessions.list", "chat.history",
                                                        "chat.message.get"].map(JSON.string))])])]))
        try gateway.remember(["sessionId": .string(id), "key": .string(key)], profile: "default").attached = true
        let rows = (try await gateway.rpc("session.history", ["session_id": .string(id)]).object?["messages"]?.array ?? [])
            .compactMap(\.object)
        #expect(text(rows, role: "assistant") == ["[chat.history omitted: message too large]"])
    }

    // MARK: - Context

    /// The meter reads `usage` on what the computer sends about a chat. The adapter sent none, so Context
    /// window said "Not reported yet" for good.
    @Test func theContextMeterFillsInWhenAChatOpensAndAfterEachReply() async throws {
        let recording = try await recording("usage", ordered: false, meter: .zero)
        let opened = try #require(recording.results.first?["info"]?.object?["usage"]?.object)
        #expect(opened["context_max"] == .integer(120_000))
        #expect(opened["context_used"] == .integer(11))
        #expect(opened["model"] == .string("fake-model"))
        await recording.settle { recording.notices.contains { $0.type == "session.info" && $0.payload["usage"] != nil } }
        let after = try #require(recording.notices.last { $0.payload["usage"] != nil }?.payload)
        #expect(after["usage"]?.object?["context_used"] == .integer(11))
        #expect(after["usage"]?.object?["context_max"] == .integer(120_000))
        #expect(after["running"] == .boolean(false))
        #expect(recording.unasked.isEmpty)
        // The numbers are the Gateway's own: what its last request to the model took of the model's window.
        let usage = try await recording.gateway.rpc("session.usage", ["session_id": .string(try #require(recording.session?.id))])
        #expect(usage.object?["context_used"] == .integer(11))
        #expect(usage.object?["context_percent"] == .integer(0))
    }

    @Test func aChatWhoseUseTheGatewayDoesNotKnowReportsNone() {
        let session = OpenClawSession(id: "a", profile: "default", key: "agent:main:bighelp:test",
                                      row: ["contextTokens": .integer(120_000), "totalTokensFresh": .boolean(false)])
        #expect(session.usage == nil)
        session.row["totalTokens"] = .integer(60_000)
        #expect(session.usage == nil)
        session.row["totalTokensFresh"] = .boolean(true)
        #expect(session.usage?["context_percent"] == .integer(50))
    }
}
