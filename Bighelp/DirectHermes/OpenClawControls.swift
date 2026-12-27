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
            var usage: Object = ["model": session.row["model"] ?? .string("")]
            for (source, name) in [("inputTokens", "input"), ("outputTokens", "output"),
                                   ("totalTokens", "total"), ("contextTokens", "context_max"),
                                   ("contextUsedTokens", "context_used"), ("compactionCount", "compressions"),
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

    // Whole transcript forks use the same idempotent creation path. Don't substitute
    // a whole transcript if the selected checkpoint does not match its tip.
    private func branch(_ session: OpenClawSession, _ p: Object) async throws -> JSON {
        let parent = try await history(session)
        func visible(_ rows: [JSON]) -> [JSON] {
            rows.compactMap { value -> JSON? in
                guard let row = value.object, let role = row["role"]?.string, ["user", "assistant"].contains(role),
                      let text = row["content"]?.string, !text.isEmpty else { return nil }
                return .object(["role": .string(role), "text": .string(text)])
            }
        }
        let expected = visible(parent)
        guard p["count"]?.integer == expected.count, !session.running else {
            throw DirectHermesError.rpcRejected(code: -32601, message: HermesRefusalMessage(
                "OpenClaw can fork this chat at its latest message"))
        }
        let created = try await create(["title": p["name"] ?? .string("Fork")], parent: session)
        guard var result = created.object, let id = result["session_id"]?.string,
              let child = sessions[id], visible(try await history(child)) == expected else {
            throw DirectHermesError.invalidResponse
        }
        result["title"] = .string(child.title)
        result["parent"] = .string(session.id)
        result["messages"] = .array(expected)
        result["message_count"] = .integer(expected.count)
        return .object(result)
    }
}
