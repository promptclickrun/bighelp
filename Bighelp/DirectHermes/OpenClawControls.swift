import Foundation

extension OpenClawGateway {
    func control(_ session: OpenClawSession, _ method: String, _ p: Object) async throws -> JSON {
        if method == "session.branch" { return try await branch(session, p) }
        if method == "session.compress" {
            guard !session.running, p["focus_topic"] == nil else { throw DirectHermesError.rpcRejected(code: 4002) }
            try await refresh(session)
            let reply = try await call("sessions.compact", ["key": .string(session.key)])
            guard let compacted = reply.object?["compacted"]?.boolean else { throw DirectHermesError.invalidResponse }
            return .object(["compressed": .boolean(compacted)])
        }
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
