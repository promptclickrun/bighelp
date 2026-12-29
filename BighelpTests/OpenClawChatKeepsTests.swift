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
