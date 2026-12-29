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

    // MARK: - Files and steps

    /// The Gateway takes a `MEDIA:` line out of the live answer and names the file in none of its parts, so
    /// the file showed only after the chat was opened again; and once the Gateway listed it as an
    /// attachment, a document did not show then either. The Gateway's own list of the run's files has it
    /// each time.
    @Test func aFileTheBotSendsIsUnderTheLiveAnswerAndTheSavedOne() async throws {
        let recording = try await recording("media", ordered: false)
        let gateway = recording.gateway
        let id = try #require(recording.session?.id)
        gateway.downloadArtifact = { address, size in
            #expect(address.contains("/api/chat/media/outgoing/") && size == 26)
            return Data("made-up quarterly numbers\n".utf8)
        }
        func files(_ text: String) async throws -> (words: String, files: [Object]) {
            let answer = try #require(try await gateway.artifactRPC("attachments.resolve", ["agentId": .string("default"),
                "storedId": .string(id), "items": .array([.object(["itemId": .string("m"), "text": .string(text)])])]))
            let item = try #require(answer["items"]?.array?.first?.object)
            return (item["text"]?.string ?? "", (item["attachments"]?.array ?? []).compactMap(\.object))
        }
        let live = try #require(recording.completions.last?["text"]?.string)
        let sent = try await files(live)
        #expect(sent.words == "Here is the file.")
        #expect(sent.files.map { $0["fileName"] } == [.string("report.txt")])
        #expect(sent.files.first?["byteCount"] == .integer(26))
        // Read again at once, the Gateway still lists the answer as the bot wrote it; a little later, as an
        // answer with an attachment. Either way it is the same file, and no path in the text is followed.
        let first = (recording.results.last?["messages"]?.array ?? []).compactMap(\.object)
        let second = try await history(recording)
        let early = try #require(text(first, role: "assistant").last), later = try #require(text(second, role: "assistant").last)
        for saved in [early, later] {
            #expect(!saved.contains("MEDIA:/"))
            let read = try await files(saved)
            #expect(read.words.trimmingCharacters(in: .whitespacesAndNewlines) == "Here is the file.")
            #expect(read.files.map { $0["fileName"] } == [.string("report.txt")])
        }
        let handle = try #require(sent.files.first?["id"]?.string)
        let bytes = try #require(try await gateway.artifactRPC("attachments.fetch", ["agentId": .string("default"),
            "attachmentId": .string(handle), "offset": .integer(0)]))
        #expect(bytes["data"] == .string(Data("made-up quarterly numbers\n".utf8).base64EncodedString()))
    }

    /// OpenClaw's Tool Search runs a tool it has not handed the model through `dispatch_action`, and
    /// reports both. Hermes shows the one step: the card being made.
    @Test func aToolRunThroughToolSearchIsOneStepUnderItsOwnName() async throws {
        let recording = try await recording("tool-search")
        let steps = recording.projection.activities.filter { $0.kind == .tool }
        #expect(steps.map(\.toolName) == ["bighelp_render_summary"])
        #expect(steps.map(\.lifecycle) == [.succeeded])
        #expect(steps.first?.arguments?.contains("Dispatched card") == true)
        #expect(steps.first?.arguments?.contains("\"args\"") == false)
        #expect(BighelpToolActivityCatalog.activity(forTool: steps.first?.toolName).doneLabel == "Made a card")
        // Read again, the same step: the call under its own name, and its result with it.
        let saved = (recording.results.last?["messages"]?.array ?? []).compactMap(\.object)
        let calls = saved.flatMap { $0["tool_calls"]?.array ?? [] }.compactMap { $0.object?["function"]?.object }
        #expect(calls.map { $0["name"] } == [.string("bighelp_render_summary")])
        #expect(calls.first?["arguments"]?.object?["title"] == .string("Dispatched card"))
        #expect(saved.filter { $0["role"] == .string("tool") }.map { $0["tool_name"] } == [.string("bighelp_render_summary")])
    }

    /// Hermes has a tool search of its own under the same two names, and its steps read as they always did.
    @Test func lookingAToolUpReadsInPlainWordsOnOpenClawAlone() {
        for name in ["tool_search", "tool_describe"] {
            let step = ChatToolPhrase.phrase(forTool: OpenClawTool(name).name, arguments: nil)
            #expect(step.live == "Looking up a tool…" && step.past == "Looked up a tool")
            let hermes = ChatToolPhrase.phrase(forTool: name, arguments: nil)
            #expect(hermes.live == "Using tools…" && hermes.past == "Used tools")
            #expect(ChatToolSummary.summary(of: [hermes, hermes]) == "Called 2 tools")
        }
    }

    /// A file over 8 MB goes to the plugin in pieces, which puts it in the bot's folder; the chat then gets
    /// it by that path, as Hermes' own `file.attach` takes one. The adapter refused: it knew only files whose
    /// bytes came with the request.
    @Test func aBigFileThePluginPlacedIsAttachedByItsPath() async throws {
        let recording = try await recording("big-file")
        #expect(recording.errors.isEmpty)
        let attached = try #require(recording.results.first)
        // A second file of one name: the plugin called it Trip-2.mov, and that is the file's name now.
        let path = "/home/openclaw/workspace/uploads/2026-12-29/Trip-2.mov"
        #expect(attached["path"] == .string(path))
        #expect(attached["name"] == .string("Trip-2.mov"))
        #expect(attached["uploaded"] == .boolean(false))
        // The app's own check of the answer, as `attachBigFile` makes it.
        let reference = try DirectHermesFileAttachments.reference(.object(attached), allowsInPlace: true)
        #expect(reference == "@file:\"\(path)\"")
        // The message went as the app wrote it, and the saved one keeps the line the chat draws the file from.
        #expect(recording.answers == ["no status", "streaming", "no status"])
        let saved = (recording.results.last?["messages"]?.array ?? []).compactMap(\.object)
        #expect(text(saved, role: "user") == ["What is in this clip?\n\(reference)\n[Video attached: Trip.mov (300 KB, 4 s, 1920×1080)]"])
    }

    @Test func onlyAFileInItsPlaceIsAttachedByPath() async throws {
        let session = OpenClawSession(id: "a", profile: "default", key: "agent:main:bighelp:test", row: [:])
        for path in ["uploads/2026-12-29/a.mov", "/srv/work/../a.mov", "/srv/work/uploads/2026-12-29/", "/srv/a\nb.mov"] {
            await #expect(throws: DirectHermesError.invalidResponse) {
                try await session.stage("file.attach", ["path": .string(path), "name": .string("a.mov")])
            }
        }
        let quoted = try await session.stage("file.attach", ["path": .string("/srv/my \"work\"/uploads/2026-12-29/a.mov"),
                                                           "name": .string("a.mov")])
        #expect(quoted.object?["ref_text"] == .string("@file:'/srv/my \"work\"/uploads/2026-12-29/a.mov'"))
    }

    // MARK: - Titles

    private func title(_ name: String) async throws -> (recording: OpenClawRecording, opener: String) {
        let recording = try await recording(name, ordered: false)
        await recording.settle { recording.session?.row["label"] != nil }
        let titled = recording.notices.filter { $0.type == "session.title" }
        #expect(titled.count == 1)
        #expect(titled.first?.payload["title"] == recording.session?.row["label"])
        #expect(recording.session?.summary["title"] == recording.session?.row["label"])
        #expect(recording.unasked == ["sessions.describe"])
        return (recording, try #require(recording.session?.row["label"]?.string))
    }

    /// Hermes names a new chat from its first message at once. The Gateway names only chats its own apps
    /// made, so every chat from Bighelp stayed "New chat".
    @Test func aNewChatIsNamedAfterItsFirstMessage() async throws {
        let (recording, label) = try await title("title-none")
        #expect(label.hasPrefix("Tide tables for Harbor Point "))
        #expect(recording.answers == ["streaming"])
    }

    /// A Gateway with a small model for such work writes the title itself.
    @Test func aNewChatTakesTheTitleTheGatewayWrites() async throws {
        let (_, label) = try await title("title-model")
        #expect(label.hasPrefix("Harbor ") && label.hasSuffix(" tide tables"))
    }

    /// A chat's name is its label on the Gateway, which an agent may use once.
    @Test func aNameAnotherChatHasGetsANumber() async throws {
        let (_, label) = try await title("title-taken")
        #expect(label.hasPrefix("Tide tables for Harbor Point ") && label.hasSuffix(" 2"))
    }

    @Test func aTitleIsTheFirstLineCutAtAWord() {
        #expect(OpenClawSession.derivedTitle("  Tide tables\nfor the week ") == "Tide tables")
        #expect(OpenClawSession.derivedTitle("\n\nWhat   is the\ttide at Harbor Point?") == "What is the tide at Harbor Point?")
        #expect(OpenClawSession.derivedTitle("Please look up the tide tables for Harbor Point and the two bays north of it")
            == "Please look up the tide tables for Harbor Point…")
        #expect(OpenClawSession.derivedTitle(String(repeating: "a", count: 80)) == String(repeating: "a", count: 48) + "…")
        // A command, or a message that is only a file, has no topic to name a chat after.
        for text in ["", "  \n", "/status", "@file:\"/srv/work/uploads/2026-12-29/a.mov\"\n[File attached: a.mov (12 MB)]"] {
            #expect(OpenClawSession.derivedTitle(text) == nil)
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

    // MARK: - Compaction

    /// Compact from an ordinary pairing. The Gateway keeps its own request for it to devices that manage
    /// the Gateway, so the adapter's ended as a refusal; and what it did answer, the app read as nothing done.
    @Test func compactFoldsTheChatAndSaysWhatItSaved() async throws {
        let recording = try await recording("compact-command")
        #expect(recording.errors.isEmpty)
        let receipt = try #require(recording.results.first)
        #expect(receipt["status"] == .string("compressed"))
        #expect(receipt["before_tokens"] == .integer(11))
        #expect(receipt["after_tokens"] == .integer(915))
        // The command's own answer is no turn of the chat.
        #expect(recording.turnsStarted == 0)
        #expect(recording.replies.isEmpty)
        let usage = try #require(recording.notices.last { $0.type == "session.info" }?.payload["usage"]?.object)
        #expect(usage["context_used"] == .integer(915))
        #expect(recording.session?.running == false)
    }

    @Test func compactWithNothingToFoldIsNoFailure() async throws {
        let recording = try await recording("compact-skipped")
        #expect(recording.errors.isEmpty)
        #expect(recording.results.first?["status"] == .string("noop"))
        #expect(recording.results.first?["message"]?.string?.contains("nothing compactable") == true)
        #expect(recording.turnsStarted == 0)
    }

    /// The model wrote no usable summary. On Hermes that is an error with its reason.
    @Test func aCompactionThatFailsSaysWhy() async throws {
        let recording = try await recording("compact-failed")
        guard case .rpcRejected(let code, let message)? = recording.errors.first as? DirectHermesError else {
            Issue.record("No refusal: \(recording.answers)")
            return
        }
        #expect(code == 5005)
        #expect(message.text?.contains("could not produce a summary") == true)
        #expect(recording.turnsStarted == 0)
        // Usage › Compact says that reason. A refusal with none of its own, and Hermes, keep the app's words.
        let error = try #require(recording.errors.first)
        let said = DirectHermesCompaction.failure(error, openClaw: true)
        #expect(said.hasPrefix("OpenClaw said: ") && said.contains("could not produce a summary"))
        #expect(DirectHermesCompaction.failure(DirectHermesError.rpcRejected(code: 4009), openClaw: true)
            == "OpenClaw couldn't compact this chat. Try again when the bot isn't replying.")
        #expect(DirectHermesCompaction.failure(DirectHermesError.rpcRejected(code: 5005, message: .init("no model")), openClaw: false)
            == "Hermes couldn't compact this chat. Try again when the bot isn't replying.")
    }

    /// A device that manages the Gateway asks for the compaction itself, which leaves no command in the chat.
    @Test func aDeviceThatManagesTheGatewayCompactsWithoutACommand() async throws {
        let recording = try await recording("compact-admin")
        #expect(recording.errors.isEmpty)
        let receipt = try #require(recording.results.first)
        #expect(receipt["status"] == .string("compressed"))
        #expect(receipt["before_tokens"] == .integer(11))
        #expect(receipt["after_tokens"] == .integer(915))
        #expect(recording.notices.last { $0.type == "session.info" }?.payload["usage"]?.object?["context_used"] == .integer(915))
    }

    /// Hermes' name for the command. OpenClaw's is `/compact`; `/compress` went to the model as words.
    @Test func compressTypedInAChatCompactsIt() async throws {
        let recording = try await recording("compress-typed")
        #expect(recording.errors.isEmpty)
        #expect(recording.answers == ["streaming"])
        #expect(recording.replies == ["⚙️ Compaction finished (resulting context unknown) • Context ?/120k [Received, answer]"])
    }

    // MARK: - Plan

    /// Hermes answers `/plan` with the planning prompt to send. OpenClaw has no such command, so the words
    /// went to the model as they were and Plan mode planned nothing.
    @Test func planAsksForAPlanAndNoChanges() async throws {
        let gateway = OpenClawGateway(scope: "test") { method, _ in
            Issue.record("Nothing is asked of the Gateway for /plan: \(method)")
            throw DirectHermesError.invalidResponse
        }
        _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": .array([.string("operator.read"), .string("operator.write")])]),
                "features": .object(["methods": .array(["agents.list", "sessions.list", "chat.history",
                                                        "chat.send"].map(JSON.string))])])]))
        try gateway.remember(["sessionId": .string("a"), "key": .string("agent:main:bighelp:test")], profile: "default").attached = true
        let typed = try await gateway.rpc("slash.exec", ["session_id": .string("a"), "command": .string("/plan add a readme")])
        let picked = try await gateway.rpc("command.dispatch", ["session_id": .string("a"), "name": .string("plan"),
                                                               "arg": .string("add a readme")])
        #expect(typed == picked)
        #expect(typed.object?["type"] == .string("send"))
        let prompt = try #require(typed.object?["message"]?.string)
        #expect(prompt.hasSuffix("Task to plan:\nadd a readme"))
        #expect(prompt.contains(".openclaw/plans/"))
        // The chat shows what the person wrote, as Hermes' own history does.
        #expect(OpenClawGateway.shown(prompt) == "/plan add a readme")
        #expect(OpenClawGateway.shown(OpenClawGateway.planPrompt("")) == "/plan")
        #expect(OpenClawGateway.shown("add a readme") == "add a readme")
        // And a chat that starts with a plan is named after the task.
        #expect(OpenClawGateway.planTask(prompt).flatMap(OpenClawSession.derivedTitle) == "add a readme")
    }
}
