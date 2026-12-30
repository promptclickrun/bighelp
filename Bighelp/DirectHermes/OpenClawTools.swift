import Foundation

/// One tool call of an OpenClaw bot under the name and the arguments Hermes gives the same work. The chat's
/// steps ("Reading itinerary.md", a command's cell), the faces and the Live Activity all word a step by
/// those, so the adapter hands out every tool name through here.
///
/// The names and arguments are the ones OpenClaw 2026.12.22 lists (`tools.catalog`, `tool_describe`). Only a
/// whole name matches: a tool of an MCP server (`<server>__<tool>`) or of a plugin keeps its own name, and so
/// does one Hermes has no equal for. `BighelpToolActivityCatalog` words the common ones of those.
struct OpenClawTool: Equatable {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    let name: String
    private(set) var arguments: JSON?

    /// OpenClaw's tool, Hermes' tool, and the arguments that have another name there.
    private static let equals: [String: (name: String, arguments: [String: String])] = [
        "read": ("read_file", [:]), "write": ("write_file", [:]),
        "edit": ("patch", [:]), "apply_patch": ("patch", ["input": "patch"]),
        // Hermes' search is also its way to list a folder.
        "ls": ("search_files", [:]),
        "exec": ("terminal", ["timeoutSeconds": "timeout"]), "bash": ("terminal", ["timeoutSeconds": "timeout"]),
        "process": ("process", ["sessionId": "session_id"]),
        "web_fetch": ("web_extract", [:]),
        "view_image": ("vision_analyze", ["path": "image_url", "prompt": "question"]),
        "tts": ("text_to_speech", [:]),
        // Hermes searches, lists and reads past chats with one tool.
        "sessions_search": ("session_search", [:]), "sessions_list": ("session_search", [:]),
        "sessions_history": ("session_search", [:]),
        "sessions_spawn": ("delegate_task", ["task": "goal"]),
        "conversations_send": ("send_message", [:]), "conversations_turn": ("send_message", [:]),
        "skills_read": ("skill_view", ["relativePath": "file_path"]),
        "automations": ("cronjob_manage", [:]), "cron": ("cronjob_manage", [:]),
        "ask_user": ("clarify", [:]),
        // Hermes has these two under the same names, and words them as any other tool. OpenClaw's have words of
        // their own (`BighelpToolActivityCatalog`), so they need another name.
        "tool_search": ("openclaw_tool_search", [:]), "tool_describe": ("openclaw_tool_describe", [:]),
        "openclaw": ("openclaw_setup", [:])
    ]

    /// `arguments` is nil where a call's arguments aren't known: a helper's step, a bot at work. `details` is
    /// its result's, for a call whose start this socket never saw.
    init(_ tool: String, _ arguments: JSON? = nil, details: Object? = nil) {
        let given = arguments?.object
        var name = tool
        var fields = given ?? [:]
        if let equal = Self.equals[tool] {
            name = equal.name
            for (own, theirs) in equal.arguments {
                if let value = fields.removeValue(forKey: own) { fields[theirs] = value }
            }
        }
        let action = given?["action"]?.string
        switch tool {
        case "openclaw":
            // This native tool hands setup and repair to OpenClaw's system agent. It is not a
            // shell or a generic dispatcher. Name the deterministic config operations without
            // quoting their paths, values, or free-form delegated message (which may be sensitive).
            let message = given?["message"]?.string ?? ""
            let words = message.split(whereSeparator: \.isWhitespace)
            if words.first == "config", words.count >= 2 {
                switch words[1] {
                case "set", "unset": name = "openclaw_config_change"
                case "get", "schema": name = "openclaw_config_read"
                case "validate": name = "openclaw_config_validate"
                default: break
                }
            }
        case "exec" where given?["code"]?.string?.isEmpty == false || details?["telemetry"] != nil:
            // Code Mode's `exec` runs a JavaScript program, and Hermes' code tool only Python.
            name = tool
        case "edit":
            if let edits = given?["edits"]?.array, edits.count == 1, let edit = edits[0].object,
               let old = edit["oldText"], let new = edit["newText"] {
                fields["edits"] = nil
                fields["old_string"] = old
                fields["new_string"] = new
            }
        case "web_fetch":
            if let page = fields.removeValue(forKey: "url") { fields["urls"] = .array([page]) }
        case "ask_user":
            fields["questions"] = given?["questions"]?.array.map { .array($0.map(Self.question)) }
        case "browser" where action == "navigate" || action == "open":
            guard let page = fields.removeValue(forKey: "targetUrl") else { break }
            name = "browser_navigate"
            fields["url"] = page
        case "message" where given == nil || action == "send": name = "send_message"
        case "message" where action == "react": name = "react_to_message"
        case "process" where action == "send-keys" || action == "paste": fields["action"] = .string("write")
        // The Gateway's shared terminals, which Hermes has under two names. `terminal` is a command there.
        case "terminal" where action == "close": name = "close_terminal"
        case "terminal" where action != nil && action != "input": name = "read_terminal"
        default: break
        }
        self.name = name
        self.arguments = given == nil ? arguments : .object(fields)
    }

    private static func question(_ value: JSON) -> JSON {
        guard let row = value.object, let question = row["question"] else { return value }
        var asked: Object = ["question": question]
        asked["choices"] = row["options"]?.array.map { .array($0.compactMap { $0.object?["label"] }) }
        asked["multi_select"] = row["multiSelect"]
        return .object(asked)
    }

    /// A command's result as Hermes' `terminal` gives it: what it printed, how it ended and, when OpenClaw
    /// refused to run it, why. The Gateway says that in words, and in `details` where a program can read it.
    static func commandResult(_ text: String, details: Object?, failed: Bool) -> JSON {
        var result: Object = ["output": .string(text)]
        if let code = details?["exitCode"]?.integer {
            result["exit_code"] = .integer(code)
            // Hermes' output is only what the command printed.
            let note = "\n\n(Command exited with code \(code))"
            if text.hasSuffix(note) { result["output"] = .string(String(text.dropLast(note.count))) }
        } else if failed, let refusal = try? JSONDecoder().decode(Object.self, from: Data(text.utf8)),
                  let error = refusal["error"]?.string {
            result = ["output": .string(""), "error": .string(error)]
        }
        return .object(result)
    }
}
