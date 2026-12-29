import Foundation

extension OpenClawGateway {
    func control(_ session: OpenClawSession, _ method: String, _ p: Object) async throws -> JSON {
        if method == "session.branch" { return try await branch(session, p) }
        if method == "session.compress" { return try await compress(session, focus: p["focus_topic"]?.string) }
        if method == "session.usage" {
            try await refresh(session)
            // The context in use is what the Gateway counted last (`usage`); the row has no field of that name.
            var usage = session.usage ?? [:]
            usage["model"] = session.row["model"] ?? .string("")
            for (source, name) in [("inputTokens", "input"), ("outputTokens", "output"),
                                   ("totalTokens", "total"), ("contextTokens", "context_max"),
                                   ("compactionCount", "compressions"),
                                   ("cacheRead", "cache_read"), ("cacheWrite", "cache_write")] {
                usage[name] = session.row[source]
            }
            return .object(usage)
        }
        let key = try OpenClawWorkspace.required(p["key"])
        if method == "config.set" {
            let value = try OpenClawWorkspace.required(p["value"])
            var patch: Object = ["key": .string(session.key), "expectedSessionId": .string(session.id)]
            switch key {
            case "model":
                let args = value.components(separatedBy: " ")
                if args.count == 2, args[1] == "--session", !args[0].isEmpty {
                    patch["model"] = .string(args[0])
                } else if args.count == 4, args[1] == "--provider", args[3] == "--session",
                          !args[0].isEmpty, !args[2].isEmpty {
                    patch["model"] = .string(args[2] + "/" + args[0])
                } else { throw DirectHermesError.invalidResponse }
            case "reasoning":
                guard p["scope"]?.string == "session" else { throw DirectHermesError.invalidResponse }
                patch["thinkingLevel"] = value == "reset" ? .null : .string(value == "none" ? "off" : value)
            case "fast":
                guard p["scope"]?.string == "session", ["fast", "normal"].contains(value) else {
                    throw DirectHermesError.invalidResponse
                }
                patch["fastMode"] = .boolean(value == "fast")
            default: throw DirectHermesError.rpcRejected(code: -32601)
            }
            let reply = try await call("sessions.patch", patch)
            guard reply.object?["ok"]?.boolean == true else { throw DirectHermesError.invalidResponse }
        }
        try await refresh(session)
        let value: JSON
        switch key {
        case "model": value = session.row["model"] ?? .null
        case "reasoning":
            let level = session.row["thinkingLevel"]?.string ?? session.row["thinkingDefault"]?.string ?? ""
            value = .string(level == "off" ? "none" : level)
        case "fast": value = .string(session.row["effectiveFastMode"]?.boolean == true ? "fast" : "normal")
        default: throw DirectHermesError.rpcRejected(code: -32601)
        }
        return .object(["key": .string(key), "value": value, "scope": .string("session"),
                        "confirm_required": .boolean(false)])
    }

    /// Compact, with Hermes' receipt. A device that manages the Gateway asks for the compaction itself. Any
    /// other has only the Gateway's `/compact` command, which also takes what to keep in mind (Hermes'
    /// focus). The command answers in words, so whether it folded anything is read from what it left in
    /// the chat: a compaction's own line, saved just before the command's.
    private func compress(_ session: OpenClawSession, focus: String?) async throws -> JSON {
        try await refresh(session)
        // Hermes' "busy": nothing ran.
        guard !session.running, session.waiting.isEmpty else { throw DirectHermesError.rpcRejected(code: 4009) }
        let focus = focus?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard focus.utf8.count <= 4_096, !focus.contains(where: \.isNewline) else {
            throw DirectHermesError.rpcRejected(code: 4002)
        }
        var receipt: Object = ["status": .string("noop")]
        var failure: String?
        if focus.isEmpty, scopes.contains("operator.admin"), methods.contains("sessions.compact") {
            guard let reply = try await call("sessions.compact", ["key": .string(session.key)]).object,
                  let compacted = reply["compacted"]?.boolean else { throw DirectHermesError.invalidResponse }
            let reason = reply["reason"]?.string.map { String($0.prefix(2_000)) }
            receipt["message"] = reason.map(JSON.string)
            if reply["ok"] == .boolean(false) { failure = reason ?? "OpenClaw could not compact this chat." }
            if compacted {
                receipt["status"] = .string("compressed")
                receipt["before_tokens"] = reply["result"]?.object?["tokensBefore"]
                receipt["after_tokens"] = reply["result"]?.object?["tokensAfter"]
            }
        } else {
            guard canSend else { throw DirectHermesError.rpcRejected(code: 4030) }
            let run = UUID().uuidString.lowercased()
            let answer = try await command(session, focus.isEmpty ? "/compact" : "/compact " + focus, run: run)
            let notice = String(Self.text(answer["message"]?.object?["content"]).prefix(2_000))
            receipt["message"] = .string(notice)
            let tail = (try await call("chat.history", ["sessionKey": .string(session.key), "limit": .integer(4)])
                .object?["messages"]?.array ?? []).compactMap(\.object)
            if answer["state"] == .string("final"),
               let asked = tail.firstIndex(where: { $0["idempotencyKey"] == .string(run + ":user") }), asked > 0,
               let folded = tail[asked - 1]["__openclaw"]?.object, folded["kind"] == .string("compaction"),
               (tail[asked - 1]["timestamp"]?.number ?? 0) >= (tail[asked]["timestamp"]?.number ?? .infinity) {
                receipt["status"] = .string("compressed")
                receipt["before_tokens"] = folded["tokensBefore"]
                receipt["after_tokens"] = folded["tokensAfter"]
            } else if answer["state"] != .string("final") || !notice.localizedCaseInsensitiveContains("skipped") {
                // Nothing was folded, and not for want of anything to fold.
                failure = notice.isEmpty ? "OpenClaw could not compact this chat." : notice
            }
        }
        try? await refresh(session)
        // Hermes ends a compaction that failed as an error with its reason.
        if let failure { throw DirectHermesError.rpcRejected(code: 5005, message: HermesRefusalMessage(failure, openClaw: true)) }
        if receipt["status"] == .string("compressed") {
            // The lighter context, as Hermes sends it with its receipt.
            let events = inform(session, used: receipt["after_tokens"]?.integer)
            if !events.isEmpty { publish?(events) }
        }
        return .object(receipt)
    }

    /// Runs a Gateway command for the app and gives back the frame that answers it. The run is the
    /// adapter's own (`activity` keeps it out of the chat). The Gateway names a run by the key it is sent with.
    private func command(_ session: OpenClawSession, _ text: String, run: String) async throws -> Object {
        session.commands.insert(run)
        defer {
            session.commands.remove(run)
            session.commandAnswers[run] = nil
        }
        let receipt = try await send(["sessionKey": .string(session.key), "sessionId": .string(session.id),
            "expectedSessionId": .string(session.id), "idempotencyKey": .string(run), "message": .string(text),
            "queueMode": .string("followup")], waitingIn: nil)
        guard receipt.object?["runId"] == .string(run) else { throw DirectHermesError.invalidResponse }
        if let early = session.commandAnswers.removeValue(forKey: run) { return early }
        let wait = commandWait
        return try await withCheckedThrowingContinuation { continuation in
            session.commandWaits[run] = continuation
            Task { @MainActor in
                try? await Task.sleep(for: wait)
                // The command went, and may still do its work: the app's own wait for a compaction ends the same way.
                session.commandWaits.removeValue(forKey: run)?.resume(throwing: DirectHermesError.timedOut(outcomeUnknown: true))
            }
        }
    }

    /// The words after a command's name, when `text` is that command.
    static func argument(of command: String, in text: String) -> String? {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard typed.hasPrefix(command), typed.dropFirst(command.count).first.map(\.isWhitespace) ?? true else { return nil }
        return typed.dropFirst(command.count).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let planMark = "[/plan — plan mode]"
    private static let planNothing = "(No task was given. Plan what this conversation has been working toward, or ask what to plan.)"

    /// Hermes' `/plan` is a prompt it writes for the turn: plan, save the plan, change nothing else. OpenClaw
    /// has no such command, so this is that prompt for an OpenClaw bot, with the task last so that `shown`
    /// can give the person's own words back.
    static func planPrompt(_ task: String) -> String {
        let task = task.trimmingCharacters(in: .whitespacesAndNewlines)
        return [planMark, "", "For this turn, plan only.", "",
            "- Do not implement anything, and do not edit any file but the plan itself.",
            "- Do not run a command that changes something, commit, push or act outside this computer. Read what you need.",
            "- Save the plan as Markdown in this chat's folder, as `.openclaw/plans/YYYY-MM-DD_HHMMSS-<slug>.md`. "
                + "Make the folder if it is not there.",
            "- Write it for someone who has not seen this work: the goal, the approach, then small steps that name "
                + "exact files and commands, how to check each one, and what is still open.",
            "- Then answer briefly with what you planned and the plan's path. Do not start on it in this turn.",
            "", "Task to plan:", task.isEmpty ? planNothing : task].joined(separator: "\n")
    }

    /// The task in a message `planPrompt` wrote (empty when none was given); nil for any other message.
    static func planTask(_ text: String) -> String? {
        guard text.hasPrefix(planMark), let task = text.range(of: "\nTask to plan:\n", options: .backwards) else { return nil }
        let words = String(text[task.upperBound...])
        return words == planNothing ? "" : words
    }

    /// What the person wrote, for a message sent in its place. Hermes' own history does the same for its `/plan`.
    static func shown(_ text: String) -> String {
        guard let task = planTask(text) else { return text }
        return task.isEmpty ? "/plan" : "/plan " + task
    }

    /// Prefer native turn boundaries. An intervening checkpoint needs a
    /// server-side prefix copy. The caller never supplies transcript text.
    private func branch(_ session: OpenClawSession, _ p: Object) async throws -> JSON {
        let parent = try await history(session, includeEntryIDs: true)
        func visible(_ rows: [JSON]) -> [JSON] {
            rows.filter { value in
                guard let row = value.object, let role = row["role"]?.string, ["user", "assistant"].contains(role),
                      let text = row["content"]?.string else { return false }
                return !text.isEmpty
            }
        }
        func messages(_ rows: [JSON]) -> [JSON] {
            rows.map { .object(["role": $0.object?["role"] ?? .null, "text": $0.object?["content"] ?? .null]) }
        }
        let rows = visible(parent)
        guard let count = p["count"]?.integer, count > 0, count <= rows.count, !session.running else {
            throw DirectHermesError.rpcRejected(code: 4002)
        }
        let expected = messages(Array(rows.prefix(count)))
        let title = p["name"] ?? .string("Fork")
        let child: OpenClawSession
        if count == rows.count, rows.last?.object?["role"] == .string("assistant") {
            let created = try await create(["title": title], parent: session)
            guard let id = created.object?["session_id"]?.string, let fork = sessions[id] else {
                throw DirectHermesError.invalidResponse
            }
            child = fork
        } else if count < rows.count, rows[count].object?["role"] == .string("user"),
                  methods.contains("sessions.fork"), methods.contains("sessions.patch"),
                  let entry = rows[count].object?["entry_id"]?.string, !entry.isEmpty {
            let fork = try await call("sessions.fork", ["sessionKey": .string(session.key), "entryId": .string(entry)])
            let agent = try await workspace.agentID(session.profile)
            guard let key = fork.object?["sessionKey"]?.string, key.hasPrefix("agent:\(agent):dashboard:"),
                  key != session.key, keyIndex[key] == nil else { throw DirectHermesError.invalidResponse }
            let described = try await call("sessions.describe", ["key": .string(key)])
            guard let row = described.object?["session"]?.object, row["key"]?.string == key,
                  row["agentId"]?.string == agent, row["kind"]?.string == "direct",
                  let source = row["forkSource"]?.object, source["sessionId"]?.string == session.id,
                  source["sessionKey"]?.string == session.key, source["entryId"]?.string == entry else {
                throw DirectHermesError.invalidResponse
            }
            child = try remember(row, profile: session.profile)
            _ = try await edit(child, fields: ["title": title])
        } else {
            guard methods.contains("bighelp.checkpoint"), canSend,
                  let entry = rows[count - 1].object?["entry_id"]?.string, !entry.isEmpty else {
                throw DirectHermesError.rpcRejected(code: -32601, message: HermesRefusalMessage(
                    "This checkpoint requires Bighelp conversation access on the OpenClaw host.", openClaw: true))
            }
            let agent = try await workspace.agentID(session.profile)
            let copy = try await call("bighelp.checkpoint", ["source": .string(agent), "key": .string(session.key),
                "sessionId": .string(session.id), "entry": .string(entry), "title": title])
            guard let key = copy.object?["key"]?.string, key.hasPrefix("agent:\(agent):bighelp:"),
                  key != session.key, keyIndex[key] == nil, let id = copy.object?["sessionId"]?.string,
                  id != session.id else { throw DirectHermesError.invalidResponse }
            let described = try await call("sessions.describe", ["key": .string(key)])
            guard let row = described.object?["session"]?.object, row["key"] == .string(key),
                  row["agentId"] == .string(agent), row["sessionId"] == .string(id),
                  row["kind"] == .string("direct") else { throw DirectHermesError.invalidResponse }
            child = try remember(row, profile: session.profile)
        }
        guard messages(visible(try await history(child, includeEntryIDs: true))) == expected else { throw DirectHermesError.invalidResponse }
        child.attached = true
        var result = child.snapshot(omitted: false).object ?? [:]
        result["title"] = .string(child.title)
        result["parent"] = .string(session.id)
        result["messages"] = .array(expected)
        result["message_count"] = .integer(expected.count)
        return .object(result)
    }
}
