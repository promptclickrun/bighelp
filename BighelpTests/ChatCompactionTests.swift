import Foundation
import Testing
@testable import Bighelp

/// Advanced › Compact and Hermes' own compaction show the rail above the message box:
/// compacting while Hermes says so, then Done with what it saved.
@MainActor
struct ChatCompactionTests {
    @Test func hermesStatusTextGivesTheMessagesAndTokens() {
        let counts = ChatCompaction.counts(in: "⠋ compressing 48 messages (~41,200 tok)…")
        #expect(counts.messages == 48)
        #expect(counts.tokens == 41_200)
        let plain = ChatCompaction.counts(in: "Compacting context…")
        #expect(plain.messages == nil && plain.tokens == nil)
    }

    /// Hermes announces an automatic attempt before it knows there's anything to fold. On a
    /// host with a fixed `compression.threshold_tokens` (or a context engine such as LCM) that
    /// happens on chats with most of their window left; with nothing folded, the rail never shows.
    @Test func anAttemptWithNothingToFoldNeverShows() async throws {
        let fixture = try CompactionFixture()
        defer { fixture.close() }
        try await fixture.client.recover(epoch: "epoch")
        fixture.status("compacting", "📦 Preflight compression: ~114,586 tokens >= 96,000 threshold. This may take a moment.")
        #expect(fixture.model.compaction?.phase == .announced)
        #expect(fixture.model.compaction?.isShown == false)
        fixture.status("compacting", "🗜️ Compacting context — summarizing earlier conversation so I can continue...")
        fixture.status("thinking", "Thinking")
        #expect(fixture.model.compaction == nil, "No commit from Hermes: no Done")
    }

    /// A real compaction is still running after the wait, so it shows, and Hermes' commit
    /// ("compacted") turns it into Done.
    @Test func aRealCompactionShowsThenHermesCommitSaysDone() async throws {
        let fixture = try CompactionFixture()
        defer { fixture.close() }
        try await fixture.client.recover(epoch: "epoch")
        fixture.status("compacting", "🗜️ Compacting context — summarizing earlier conversation so I can continue...")
        try await Task.sleep(for: ChatCompaction.showAfter + .milliseconds(300))
        #expect(fixture.model.compaction?.phase == .compacting)
        #expect(fixture.model.compaction?.isShown == true)
        fixture.status("compacting", "🗜️ Compacting context — still summarizing earlier conversation so I can continue...")
        #expect(fixture.model.compaction?.phase == .compacting)
        fixture.status("compacted", "✓ Context compaction complete — continuing turn...")
        #expect(fixture.model.compaction?.phase == .done)
    }

    /// Hermes tags notices "compacting" too: they say something about compaction, not that it runs.
    @Test func noticesAboutCompactionStartNothing() async throws {
        let fixture = try CompactionFixture()
        defer { fixture.close() }
        try await fixture.client.recover(epoch: "epoch")
        for notice in [
            "⚠️  Session compressed 3 times — accuracy may degrade. Consider /new to start fresh.",
            "⚠ Compression model sonnet (helper) context is 120,000 tokens, but the main model's compression "
                + "threshold was 825,000 tokens. Auto-lowered this session's threshold to 120,000 tokens so compression can run.",
            "⚠ Configured auxiliary compression provider 'helper' is unavailable, so older messages in long chats "
                + "will be cut without a summary.",
            "❌ Context compression failed: the summary model refused",
            "Context is over the threshold but compression is currently blocked",
        ] {
            fixture.status("compacting", notice)
            #expect(fixture.model.compaction == nil, "\(notice)")
        }
        #expect(ChatCompaction.isProgress("📦 Pre-API compression: ~90,000 tokens near the context/output limit. Compacting before the next model call."))
        #expect(ChatCompaction.isProgress("💤 Resumed after 3600s idle — compacting ~120,000 tokens before continuing."))
        #expect(ChatCompaction.isProgress("🗜️ Context too large (~250,000 tokens) — compressing (1/3)..."))
    }

    /// A commit whose start went unseen (or was a notice) still says Done: Hermes only sends it for real work.
    @Test func aCommitAloneSaysDone() async throws {
        let fixture = try CompactionFixture()
        defer { fixture.close() }
        try await fixture.client.recover(epoch: "epoch")
        fixture.status("compacted", "✓ Context compaction complete — continuing turn...")
        #expect(fixture.model.compaction?.phase == .done)
    }

    /// Advanced › Compact: Hermes says "ready" just before its receipt, which must not end it.
    @Test func compactWaitsForItsReceipt() async throws {
        let fixture = try CompactionFixture()
        defer { fixture.close() }
        try await fixture.client.recover(epoch: "epoch")
        fixture.model.beginCompaction()
        fixture.status("compressing", "⠋ compressing 48 messages (~41,200 tok)…")
        fixture.status("ready", "ready")
        #expect(fixture.model.compaction?.phase == .compacting)
        #expect(fixture.model.compaction?.messages == 48)
        fixture.model.finishCompaction(tokensBefore: 41_200, tokensAfter: 6_100)
        #expect(fixture.model.compaction?.phase == .done)
    }

    /// Done never shows the chat's unchanged usage as what's left.
    @Test func doneNeverReportsAnUnchangedReadingAsWhatsLeft() {
        let model = ChatModel(conversationID: "c", client: ConversationFixtureClient(), initialItems: [])
        model.sessionContext = .init(sessionId: "s", model: "m", contextUsed: 103_000, contextMax: 1_000_000,
                                     contextPercent: 10, compressions: 0, isCompacting: false, updatedAt: 0)
        model.announceCompaction(status: "🗜️ Compacting context — summarizing earlier conversation so I can continue...")
        model.confirmCompaction()
        #expect(model.compaction?.phase == .done)
        #expect(model.compaction?.tokensBefore == 103_000)
        #expect(model.compaction?.tokensAfter == nil)
    }

    @Test func compactAsksHermesAndShowsWhatItSaved() async throws {
        let fixture = try CompactionFixture()
        defer { fixture.close() }
        try await fixture.client.recover(epoch: "epoch")
        fixture.rpc.compressReceipt = ["status": .string("compressed"), "removed": .integer(40),
                                       "before_tokens": .integer(41_200), "after_tokens": .integer(6_100)]
        try await fixture.client.compact(conversationID: fixture.client.conversationID)
        #expect(fixture.rpc.calls.last?.method == "session.compress")
        #expect(fixture.rpc.calls.last?.params["session_id"] == .string("runtime"))
        #expect(fixture.model.compaction?.phase == .done)
        #expect(fixture.model.compaction?.tokensBefore == 41_200)
        #expect(fixture.model.compaction?.tokensAfter == 6_100)
    }

    @Test func compactWithNothingToFoldShowsNothing() async throws {
        let fixture = try CompactionFixture()
        defer { fixture.close() }
        try await fixture.client.recover(epoch: "epoch")
        fixture.rpc.compressReceipt = ["status": .string("aborted")]
        try await fixture.client.compact(conversationID: fixture.client.conversationID)
        #expect(fixture.model.compaction == nil)
    }

    // MARK: Hermes v1 (#1144), with the answers a 1.0.3 gateway gives

    @Test(arguments: [false, true])
    func compactWorksOnHermesV1(namesItsTurns: Bool) async throws {
        let fixture = try CompactionFixture()
        defer { fixture.close() }
        try await fixture.client.recover(epoch: "epoch")
        fixture.rpc.isV1 = true
        if namesItsTurns { fixture.client.noteExecutionGeneration(.integer(29)) }
        try await fixture.client.compact(conversationID: fixture.client.conversationID)
        #expect(fixture.rpc.calls.map(\.method)
            == (namesItsTurns ? [] : ["session.compress"]) + ["session.resume", "session.mutate"])
        var mutation = try #require(fixture.rpc.calls.last?.params)
        #expect(mutation.removeValue(forKey: "request_id")?.string?.isEmpty == false)
        // A closed set of fields: a `profile` here is refused as invalid_params.
        #expect(mutation == ["session_id": .string("runtime"), "operation": .string("compress"),
                             "payload": .object([:]), "expected_revision": .integer(30),
                             "expected_generation": .integer(30)])
        #expect(fixture.model.compaction?.phase == .done)
    }

    /// A rename or another device moved the chat on between the read and the request: read again, once.
    @Test(arguments: [1, 2])
    func aMovedChatIsReadAgainOnce(conflicts: Int) async throws {
        let fixture = try CompactionFixture()
        defer { fixture.close() }
        try await fixture.client.recover(epoch: "epoch")
        fixture.rpc.isV1 = true
        fixture.rpc.conflicts = conflicts
        if conflicts == 1 {
            try await fixture.client.compact(conversationID: fixture.client.conversationID)
            #expect(fixture.model.compaction?.phase == .done)
        } else {
            await #expect(throws: DirectHermesError.self) {
                try await fixture.client.compact(conversationID: fixture.client.conversationID)
            }
            #expect(fixture.model.compaction == nil)
        }
        #expect(fixture.rpc.calls.filter { $0.method == "session.mutate" }.count == 2)
    }

    @Test func nothingToFoldOnHermesV1ShowsNoDone() async throws {
        let fixture = try CompactionFixture()
        defer { fixture.close() }
        try await fixture.client.recover(epoch: "epoch")
        fixture.rpc.isV1 = true
        fixture.rpc.mutation = ["operation": .string("compress"), "status": .string("noop"),
                                "summary": .object(["noop": .boolean(true),
                                                    "headline": .string("No changes from compression: 0 messages")])]
        try await fixture.client.compact(conversationID: fixture.client.conversationID)
        #expect(fixture.model.compaction == nil)
    }

    /// The commit's own event, for a compaction that outlasted its request or ran on another device.
    @Test func hermesV1sCommitSaysDone() async throws {
        let fixture = try CompactionFixture()
        defer { fixture.close() }
        try await fixture.client.recover(epoch: "epoch")
        fixture.client.receive(.init(type: "session.updated", sessionID: "runtime",
                                     payload: ["operation": .string("rename"), "revision": .integer(31)], sequence: nil))
        #expect(fixture.model.compaction == nil)
        fixture.client.receive(.init(type: "session.updated", sessionID: "runtime",
                                     payload: ["operation": .string("compress"), "revision": .integer(32)], sequence: nil))
        #expect(fixture.model.compaction?.phase == .done)
        #expect(fixture.model.lastCompactionAt != nil)
    }

    /// v1 lists /compress and refuses it as a command; typed, it compacts and says what Hermes reports.
    @Test(arguments: ["/compress", "/compact keep the names"])
    func typedCompressRunsOnHermesV1(text: String) async throws {
        let fixture = try CompactionFixture()
        defer { fixture.close() }
        try await fixture.client.recover(epoch: "epoch")
        fixture.rpc.isV1 = true
        fixture.model.draft = text
        await fixture.model.send()
        #expect(fixture.rpc.calls.map(\.method) == ["slash.exec", "session.resume", "session.mutate"])
        #expect(fixture.rpc.calls.last?.params["payload"]
            == .object(text == "/compress" ? [:] : ["focus": .string("keep the names")]))
        #expect(fixture.model.items.contains {
            $0.content == .message("Compressed: 60 → 56 messages\nApprox request size: ~12,420 → ~3,429 tokens")
        })
        #expect(fixture.model.failureMessage == nil)
        #expect(!fixture.model.isSending)
        #expect(fixture.client.journal.unresolved.isEmpty)
        #expect(!fixture.client.needsRecovery)
    }

    @Test func onlyCompressIsRunAnotherWay() {
        #expect(DirectHermesCompaction.focus(typed: " /Compress here 4 ") == "here 4")
        #expect(DirectHermesCompaction.focus(typed: "/compress") == "")
        #expect(DirectHermesCompaction.focus(typed: "/compression") == nil)
        #expect(DirectHermesCompaction.focus(typed: "compress") == nil)
    }
}

@MainActor
private final class CompactionFixture {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let rpc = CompactionRPC()
    let client: DirectHermesConversationClient
    let model: ChatModel

    init() throws {
        client = try DirectHermesConversationClient(rpc: rpc, hostIdentity: "host", profile: "default",
            runtimeID: "runtime", storedID: "saved", title: "Chat", epoch: "epoch", drafts: .init(root: root))
        model = ChatModel(conversationID: client.conversationID, client: client)
        client.model = model
    }

    func status(_ kind: String, _ text: String) {
        client.receive(.init(type: "status.update", sessionID: "runtime",
                             payload: ["kind": .string(kind), "text": .string(text)], sequence: nil))
    }

    func close() {
        client.suspend()
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private final class CompactionRPC: DirectHermesRPC {
    var onEvent: ((DirectHermesEvent) -> Void)?
    var compressReceipt: [String: BighelpJSONValue] = [:]
    var isV1 = false
    var conflicts = 0
    var mutation: [String: BighelpJSONValue] = [
        "session_id": .string("runtime"), "revision": .integer(31), "execution_generation": .integer(31),
        "operation": .string("compress"), "message_count": .integer(56),
        "summary": .object(["noop": .boolean(false), "aborted": .boolean(false),
                            "headline": .string("Compressed: 60 → 56 messages"),
                            "token_line": .string("Approx request size: ~12,420 → ~3,429 tokens"), "note": .null]),
    ]
    private(set) var calls: [(method: String, params: [String: BighelpJSONValue])] = []

    func request(_ method: String, params: [String: BighelpJSONValue]) async throws -> BighelpJSONValue {
        switch method {
        case "session.events.since":
            return .object(["epoch": .string("epoch"), "latest_seq": .integer(0), "truncated": .boolean(false),
                            "events": .array([]), "count": .integer(0)])
        case "session.activate":
            return .object(["session_id": .string("runtime"), "stored_session_id": .string("saved"),
                            "running": .boolean(false), "messages": .array([])])
        case "subagent.list":
            return .object(["subagents": .array([])])
        case "session.compress":
            calls.append((method, params))
            if isV1 { throw DirectHermesError.rpcRejected(code: -32601, message: .init("unknown method")) }
            return .object(compressReceipt)
        case "slash.exec" where isV1:
            calls.append((method, params))
            throw DirectHermesError.rpcRejected(code: 4001, message: .init("unsupported_command"))
        case "session.resume" where isV1:
            calls.append((method, params))
            return .object(["session_id": .string("runtime"), "stored_session_id": .string("runtime"),
                            "revision": .integer(30), "execution_generation": .integer(30)])
        case "session.mutate" where isV1:
            calls.append((method, params))
            if conflicts > 0 {
                conflicts -= 1
                throw DirectHermesError.rpcRejected(code: 4001, message: .init("revision_conflict"))
            }
            return .object(mutation)
        default:
            throw DirectHermesError.invalidResponse
        }
    }

    func disconnect() async {}
}
