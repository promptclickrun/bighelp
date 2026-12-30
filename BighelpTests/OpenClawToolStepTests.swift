import Foundation
import Testing
@testable import Bighelp

/// The steps under an answer on an OpenClaw computer, through what a real Gateway broadcast and saved
/// (`Fixtures/OpenClawChat/tools*.jsonl`, OpenClaw 2026.12.22). OpenClaw names its tools and their arguments
/// its own way, and the app words a step by Hermes' names: nearly every step read "Using tools…".
@MainActor
struct OpenClawToolStepTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    private func recording(_ name: String) async throws -> OpenClawRecording {
        let recording = try OpenClawRecording(name, folder: "OpenClawChat")
        await recording.play()
        return recording
    }

    private func live(_ recording: OpenClawRecording) -> [ChatActivityEvent] {
        recording.projection.activities.filter { $0.kind == .tool }
    }

    /// The chat opened again, through the app's own reader of saved history.
    private func saved(_ recording: OpenClawRecording) throws -> [ChatActivityEvent] {
        let id = try #require(recording.session?.id)
        let rows = try (recording.results.last?["messages"]?.array ?? []).map { try DirectHermesHistoryRow($0, sessionID: id) }
        return try DirectHermesHistoryProjection(rows: rows, appID: "chat", profileID: "default", source: nil,
                                                 sourceOrderBase: 0).activityEvents(sessionID: "chat")
    }

    private func object(_ text: String?) throws -> Object {
        try JSONDecoder().decode(Object.self, from: Data(try #require(text).utf8))
    }

    @Test func systemAgentToolsReportTheirRealWorkWithoutQuotingSecretArguments() throws {
        let cases = [("config set models.providers.fake.apiKey a-secret", "openclaw_config_change", "Requesting an OpenClaw settings change…"),
                     ("config get agents.defaults.model", "openclaw_config_read", "Reading OpenClaw settings…"),
                     ("config validate", "openclaw_config_validate", "Checking OpenClaw settings…"),
                     ("Please repair provider configuration", "openclaw_setup", "Asking OpenClaw to set up or repair…")]
        for (message, expectedName, label) in cases {
            let arguments: BighelpJSONValue = .object(["message": .string(message)])
            let call = OpenClawTool("openclaw", arguments)
            #expect(call.name == expectedName)
            let json = String(decoding: try JSONEncoder().encode(arguments), as: UTF8.self)
            #expect(ChatToolPhrase.phrase(forTool: call.name, arguments: json).live == label)
        }
    }

    @Test func aStepSaysWhatTheBotDidLiveAndWhenTheChatIsReadAgain() async throws {
        let recording = try await recording("tools")
        let words = ["Wrote itinerary.md", "Read itinerary.md", "Edited itinerary.md", "Edited a file", "Searched files",
                     "Read itinerary.md", "Ran sort", "Read example.com", "Searched memory", "Used tools"]
        let steps = live(recording)
        #expect(steps.map(\.toolPhrase.past) == words)
        #expect(steps.map(\.toolName) == ["write_file", "read_file", "patch", "patch", "search_files", "terminal", "terminal",
                                          "web_extract", "memory_search", "notes__read"])
        // One step under one name: the call, its result and what the chat reads back later.
        let again = try saved(recording)
        #expect(again.map(\.toolCallID) == steps.map(\.toolCallID))
        #expect(again.map(\.toolName) == steps.map(\.toolName))
        #expect(again.map(\.toolPhrase.past) == words)
        #expect(try again.map { try object($0.arguments) } == steps.map { try object($0.arguments) })
        #expect(again.allSatisfy { $0.result?.isEmpty == false })
        // An MCP server's own `read` is not the bot reading a file.
        #expect(steps.last?.presentationDetail == "notes__read")
    }

    @Test func aStepsArgumentsHaveTheNamesTheAppReads() async throws {
        let steps = live(try await recording("tools"))
        #expect(try steps.prefix(9).map { try object($0.arguments) } == [
            ["path": .string("itinerary.md"), "content": .string("# Kyoto\nDay 1: Gion\n")],
            ["path": .string("itinerary.md")],
            ["path": .string("itinerary.md"), "old_string": .string("Day 1: Gion"),
             "new_string": .string("Day 1: Gion and Kiyomizu")],
            ["patch": .string("*** Begin Patch\n*** Add File: packing.md\n+Umbrella\n*** End Patch")],
            ["path": .string(".")],
            ["title": .string("Count the lines"), "command": .string("wc -l itinerary.md"), "timeout": .integer(20)],
            ["command": .string("sort missing.md")],
            ["urls": .array([.string("https://example.com/gion")])],
            ["query": .string("Kyoto")]
        ])
    }

    /// A command's cell reads Hermes' result: what it printed and its exit code. The Gateway's `isError` is
    /// false for a command that failed, so its step had nothing to say so by.
    @Test func aCommandKeepsItsOutputAndHowItEnded() async throws {
        let recording = try await recording("tools")
        for steps in [live(recording), try saved(recording)] {
            let commands = try steps.filter { $0.toolName == "terminal" }.map { try object($0.result) }
            #expect(commands == [
                ["output": .string("2 itinerary.md"), "exit_code": .integer(0)],
                ["output": .string("sort: cannot read: missing.md: No such file or directory"), "exit_code": .integer(2)]
            ])
        }
    }

    /// Claude's and GPT's newer models run every tool from a program of their own (Code Mode). Its `exec`
    /// takes JavaScript, not a shell command, and the tools the program ran are steps as well.
    @Test func aProgramAndTheToolsItRanAreStepsOfTheirOwn() async throws {
        let recording = try await recording("tools-code-mode")
        let steps = live(recording)
        #expect(steps.map(\.toolName) == ["exec", "write_file", "read_file", "terminal"])
        #expect(steps.map(\.toolPhrase.past) == ["Ran code", "Wrote itinerary.md", "Read itinerary.md", "Read itinerary.md"])
        #expect(steps.allSatisfy { $0.lifecycle == .succeeded })
        #expect(try object(steps[0].arguments)["code"]?.string?.hasPrefix("await write(") == true)
        #expect(try object(steps[3].result) == ["output": .string("2 itinerary.md"), "exit_code": .integer(0)])
        let again = try saved(recording)
        #expect(again.map(\.toolCallID) == steps.map(\.toolCallID))
        #expect(again.map(\.toolName) == steps.map(\.toolName))
        #expect(again.map(\.toolPhrase.past) == steps.map(\.toolPhrase.past))
        // The Gateway saves a call the program made and its result as one row.
        #expect(again[1].result == "Successfully wrote 20 bytes to itinerary.md")
        #expect(again[2].result == "# Kyoto\nDay 1: Gion\n")
        #expect(try object(again[3].result) == ["output": .string("2 itinerary.md"), "exit_code": .integer(0)])
    }

    /// The same through a command's own cell: how it ended comes from its exit code.
    @Test func aCommandShowsAsItsCell() async throws {
        let recording = try await recording("tools")
        for steps in [live(recording), try saved(recording)] {
            let cells = steps.compactMap(ChatToolCodeCell.make)
            #expect(cells.map(\.code) == ["wc -l itinerary.md", "sort missing.md"])
            #expect(cells.map(\.language) == [.shell, .shell])
            #expect(cells.map(\.output) == ["2 itinerary.md", "sort: cannot read: missing.md: No such file or directory"])
            #expect(cells.map(\.exitCode) == [0, 2])
            #expect(cells.map(\.ending) == [.succeeded, .failed])
        }
        // A JavaScript program is no Python or shell cell. Its code stays in the step's plain details.
        #expect(live(try await self.recording("tools-code-mode")).compactMap(ChatToolCodeCell.make).map(\.code)
            == ["wc -l itinerary.md"])
    }

    /// Calls as the Gateway sent them (`tool` frames of the same recorded chats), and what the app is handed.
    private static let calls: [(tool: String, given: String, name: String, handed: String, words: String)] = [
        ("process", #"{"action":"list"}"#, "process", #"{"action":"list"}"#, "Checked a running command"),
        ("process", #"{"action":"kill","sessionId":"nimble-crustacean"}"#,
         "process", #"{"action":"kill","session_id":"nimble-crustacean"}"#, "Stopped a command"),
        ("sessions_search", #"{"query":"Kyoto"}"#, "session_search", #"{"query":"Kyoto"}"#, "Searched past chats"),
        ("sessions_list", "{}", "session_search", "{}", "Searched past chats"),
        ("sessions_spawn", #"{"task":"Reply with exactly HELPER_OK.","label":"Check the tides"}"#,
         "delegate_task", #"{"goal":"Reply with exactly HELPER_OK.","label":"Check the tides"}"#, "Asked another bot"),
        ("ask_user", ##"{"questions":[{"id":"color","header":"Color","question":"Which color should the report use?","options":[{"label":"Blue","description":"Calm"},{"label":"Red","description":"Loud"}]}],"timeoutSeconds":30}"##,
         "clarify", #"{"questions":[{"question":"Which color should the report use?","choices":["Blue","Red"]}],"timeoutSeconds":30}"#,
         "Asked you a question"),
        ("browser", #"{"action":"navigate","targetUrl":"https://example.com/gion"}"#,
         "browser_navigate", #"{"action":"navigate","url":"https://example.com/gion"}"#, "Opened example.com"),
        ("browser", #"{"action":"snapshot"}"#, "browser", #"{"action":"snapshot"}"#, "Browsed the web"),
        ("message", #"{"action":"send","message":"On my way."}"#, "send_message", #"{"action":"send","message":"On my way."}"#,
         "Sent a message"),
        ("message", #"{"action":"react","emoji":"👍"}"#, "react_to_message", #"{"action":"react","emoji":"👍"}"#, "Reacted"),
        ("automations", #"{"action":"list"}"#, "cronjob_manage", #"{"action":"list"}"#, "Scheduled a task"),
        ("tts", #"{"text":"Hello from Kyoto"}"#, "text_to_speech", #"{"text":"Hello from Kyoto"}"#, "Made a voice clip"),
        ("skills_read", #"{"name":"weather"}"#, "skill_view", #"{"name":"weather"}"#, "Read the weather skill"),
        ("view_image", #"{"path":"missing.png"}"#, "vision_analyze", #"{"image_url":"missing.png"}"#, "Looked at an image"),
        // The Gateway's shared terminals. Hermes' `terminal` is one command, and it reads and closes a terminal by other names.
        ("terminal", #"{"action":"list"}"#, "read_terminal", #"{"action":"list"}"#, "Read the terminal"),
        // OpenClaw's own, under its own name: agent talk reads `sessions_send`, and no to-do list is made of a progress card.
        ("sessions_send", #"{"label":"nobody","message":"hello"}"#, "sessions_send", #"{"label":"nobody","message":"hello"}"#,
         "Sent a message"),
        ("progress_card", #"{"plan":[{"step":"Pack","status":"pending"}]}"#,
         "progress_card", #"{"plan":[{"step":"Pack","status":"pending"}]}"#, "Updated the plan"),
        ("memory_get", #"{"path":"MEMORY.md"}"#, "memory_get", #"{"path":"MEMORY.md"}"#, "Read memory"),
        ("session_status", "{}", "session_status", "{}", "Used tools"),
        ("image_generate", #"{"prompt":"Gion at dusk"}"#, "image_generate", #"{"prompt":"Gion at dusk"}"#, "Made an image"),
        // Tools of an MCP server or a plugin.
        ("notes__exec", #"{"command":"rm all"}"#, "notes__exec", #"{"command":"rm all"}"#, "Used tools"),
        ("bighelp_board", #"{"action":"list"}"#, "bighelp_board", #"{"action":"list"}"#, "Posted an update"),
        ("Read", #"{"path":"a.md"}"#, "Read", #"{"path":"a.md"}"#, "Used tools")
    ]

    @Test func eachToolHasTheNameItsWorkHasOnHermes() throws {
        for call in Self.calls {
            let given = try JSONDecoder().decode(JSON.self, from: Data(call.given.utf8))
            let handed = try JSONDecoder().decode(JSON.self, from: Data(call.handed.utf8))
            let tool = OpenClawTool(call.tool, given)
            #expect(tool.name == call.name && tool.arguments == handed, "\(call.tool) \(call.given)")
            #expect(ChatToolPhrase.phrase(forTool: tool.name, arguments: DirectHermesProjection.jsonText(tool.arguments)).past
                == call.words, "\(call.tool) \(call.given)")
        }
    }

    /// A bot at work and a helper's step name the tool only.
    @Test func aToolWithNoArgumentsKnownStillReads() {
        let names = ["exec": "terminal", "read": "read_file", "message": "send_message", "browser": "browser",
                     "terminal": "terminal", "ask_user": "clarify", "notes__read": "notes__read"]
        for (tool, name) in names {
            #expect(OpenClawTool(tool).name == name)
            #expect(OpenClawTool(tool).arguments == nil)
        }
    }

    /// Several edits in one call have no name for each part on Hermes, so they stay as OpenClaw wrote them.
    @Test func severalEditsStayAsTheyAre() throws {
        let edits: JSON = .array([.object(["oldText": .string("a"), "newText": .string("b")]),
                                  .object(["oldText": .string("c"), "newText": .string("d")])])
        let tool = OpenClawTool("edit", .object(["path": .string("trip/plan.md"), "edits": edits]))
        #expect(tool.name == "patch" && tool.arguments == .object(["path": .string("trip/plan.md"), "edits": edits]))
    }

    @Test func anArgumentAlreadyUnderItsNameIsKept() {
        let command: JSON = .object(["command": .string("make"), "timeout": .integer(20)])
        #expect(OpenClawTool("exec", command).arguments == command)
        let pages: JSON = .object(["urls": .array([.string("https://example.com")])])
        #expect(OpenClawTool("web_fetch", pages).arguments == pages)
    }

    @Test func aCommandOpenClawRefusedToRunSaysWhy() {
        // Saved, the refusal is only the words of the result.
        let refused = OpenClawTool.commandResult(#"{"status":"error","tool":"exec","error":"Provide a command to start."}"#,
                                                 details: nil, failed: true)
        #expect(refused == .object(["output": .string(""), "error": .string("Provide a command to start.")]))
        // A command left running has no exit code yet, and what it printed can be anything.
        #expect(OpenClawTool.commandResult(#"{"error":"none"}"#, details: ["cwd": .string("/home/openclaw")], failed: false)
            == .object(["output": .string(#"{"error":"none"}"#)]))
    }

    /// A chat opened while a program runs sees only the end of its call.
    @Test func aProgramWhoseStartWasMissedIsNoCommand() {
        #expect(OpenClawTool("exec", nil, details: ["telemetry": .object([:]), "status": .string("completed")]).name == "exec")
        #expect(OpenClawTool("exec", nil, details: ["exitCode": .integer(0)]).name == "terminal")
    }
}
