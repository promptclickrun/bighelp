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
            var changes = true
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
            case "yolo":
                // Hermes' YOLO is one chat that runs commands without asking: here, Full access.
                guard p["scope"]?.string == "session", ["on", "off"].contains(value) else {
                    throw DirectHermesError.invalidResponse
                }
                if value == "on" {
                    // The Gateway gives Full access only to an admin pairing. Say so in plain words.
                    guard scopes.contains("operator.admin") else {
                        throw DirectHermesError.rpcRejected(code: 4030, message: HermesRefusalMessage(
                            "Full access needs this computer added with Manage this Gateway on", openClaw: true))
                    }
                    patch["permissionMode"] = .string("full")
                } else {
                    // Off goes back to the bot's own setting. A mode someone else chose stays.
                    try await refresh(session)
                    changes = session.row["permissionMode"] == .string("full")
                    patch["permissionMode"] = .null
                }
            default: throw DirectHermesError.rpcRejected(code: -32601)
            }
            if changes {
                let reply = try await call("sessions.patch", patch)
                guard reply.object?["ok"]?.boolean == true else { throw DirectHermesError.invalidResponse }
            }
        }
        try await refresh(session)
        let value: JSON
        switch key {
        case "model": value = session.row["model"] ?? .null
        case "reasoning":
            let level = session.row["thinkingLevel"]?.string ?? session.row["thinkingDefault"]?.string ?? ""
            value = .string(level == "off" ? "none" : level)
        case "fast": value = .string(session.row["effectiveFastMode"]?.boolean == true ? "fast" : "normal")
        case "yolo": value = .string(session.row["permissionMode"] == .string("full") ? "1" : "0")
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

/// A chat's controls page (Info › Session, with Advanced options on). The Gateway has a call behind
/// the context estimate, the tools the chat has, and taking the latest message back. Every other
/// part of that page stays unanswered, and the page leaves it out.
extension OpenClawGateway {
    func inspect(_ session: OpenClawSession, _ method: String) async throws -> JSON {
        switch method {
        case "session.context_breakdown":
            // The Gateway estimates the prompt before each message and drops the number again
            // later. With no estimate there is nothing true to show.
            try await refresh(session)
            guard let budget = session.row["contextBudgetStatus"]?.object,
                  let used = budget["estimatedPromptTokens"]?.integer, used >= 0,
                  let window = (budget["contextTokenBudget"] ?? session.row["contextTokens"])?.integer, window > 0 else {
                throw DirectHermesError.rpcRejected(code: -32601)
            }
            return .object(["context_used": .integer(used), "context_max": .integer(window),
                "context_percent": .integer(min(100, Int((Double(used) / Double(window) * 100).rounded()))),
                "estimated_total": .integer(used), "context_estimated": .boolean(true),
                "context_source": .string("OpenClaw's estimate before the last message"),
                "model": session.row["model"] ?? .string(""),
                "categories": .array([.object(["id": .string("prompt"), "label": .string("Prompt"), "tokens": .integer(used)])])])
        case "toolsets.list":
            guard methods.contains("tools.effective") else { throw DirectHermesError.rpcRejected(code: -32601) }
            let agent = try await workspace.agentID(session.profile)
            let reply = try await call("tools.effective", ["sessionKey": .string(session.key), "agentId": .string(agent)]).object
            guard reply?["agentId"] == .string(agent), let groups = reply?["groups"]?.array, groups.count <= 64 else {
                throw DirectHermesError.invalidResponse
            }
            // What the chat has now, read only: the Gateway sets tools in its config, not per chat.
            var names = Set<String>()
            return .object(["toolsets": .array(groups.compactMap { group in
                guard let name = (group.object?["label"] ?? group.object?["id"])?.string, !name.isEmpty,
                      name.utf8.count <= 256, let tools = group.object?["tools"]?.array, names.insert(name).inserted else { return nil }
                return .object(["name": .string(name), "description": .string(""), "tool_count": .integer(tools.count),
                                "enabled": .boolean(true)])
            })])
        case "session.undo":
            guard methods.contains("sessions.rewind") else { throw DirectHermesError.rpcRejected(code: -32601) }
            guard !session.running else { throw DirectHermesError.rpcRejected(code: 4002) }
            // Hermes' undo removes the person's latest message and what followed it. The Gateway
            // rewinds a chat to just before one of the person's messages.
            let rows = try await history(session, latest: 1, includeEntryIDs: true)
            guard let last = rows.lastIndex(where: { $0.object?["role"] == .string("user") }),
                  let entry = rows[last].object?["entry_id"]?.string else { return .object(["removed": .integer(0)]) }
            do {
                _ = try await call("sessions.rewind", ["sessionKey": .string(session.key), "entryId": .string(entry)])
            } catch DirectHermesError.rpcRejected(code: 4030, _) {
                // The Gateway rewinds a chat only for an admin pairing. Say so in plain words.
                throw DirectHermesError.rpcRejected(code: 4030, message: HermesRefusalMessage(
                    "Undo needs this computer added with Manage this Gateway on", openClaw: true))
            }
            for number in rows[last...].compactMap({ $0.object?["id"]?.integer }) { session.entries[number] = nil }
            return .object(["removed": .integer(rows.count - last)])
        default: throw DirectHermesError.rpcRejected(code: -32601)
        }
    }
}

/// A bot's Approvals setting (Advanced Options › Safety) is its exec mode on OpenClaw: Manual asks
/// (`ask`), Smart has a reviewer look first (`auto`), Off never asks (`full`). The Gateway reports
/// the posture that results as `defaultPermissionMode`, after its own and the host's limits.
extension OpenClawGateway {
    private static let approvalModes = [(hermes: "manual", exec: "ask", posture: "guarded"),
                                        (hermes: "smart", exec: "auto", posture: "workspace"),
                                        (hermes: "off", exec: "full", posture: "full")]

    /// Only a pairing that may change the Gateway's config gets the setting, so the row is
    /// there when it works. Nil leaves the request to the routes that were there before.
    func approvalPolicy(_ request: DirectHermesHTTPRequest) async throws -> JSON? {
        guard request.path == "/api/config", scopes.contains("operator.admin"),
              methods.isSuperset(of: ["config.get", "config.patch"]) else { return nil }
        if request.method == .get {
            let profile = request.query.first { $0.name == "profile" }?.value ?? "default"
            let posture = try await workspace.roster(refresh: true).first { $0.profile == profile }?
                .row["defaultPermissionMode"]?.string
            guard var config = try await workspace.http(request)?.object else { return nil }
            if let mode = Self.approvalModes.first(where: { $0.posture == posture }) {
                config["approvals"] = .object(["mode": .string(mode.hermes)])
            }
            return .object(config)
        }
        guard request.method == .put, let body = request.body, body.count == 2, let profile = body["profile"]?.string,
              let config = body["config"]?.object, config.count == 1, let approvals = config["approvals"]?.object,
              approvals.count == 1, let mode = Self.approvalModes.first(where: { approvals["mode"] == .string($0.hermes) })
        else { return nil }
        let agent = try await workspace.agentID(profile)
        guard !["__proto__", "constructor", "prototype"].contains(agent) else { throw WorkspaceClientError.invalidRequest }
        let current = try await call("config.get", [:]).object
        guard current?["valid"] == .boolean(true), let hash = current?["hash"]?.string, !hash.isEmpty,
              current?["applyFailed"] != .boolean(true), current?["appliedConfigHash"] == nil
                || current?["configRevisionHash"] == current?["appliedConfigHash"] else { throw WorkspaceClientError.conflict }
        let change: JSON = .object(["agents": .object(["entries": .object([agent: .object([
            "tools": .object(["exec": .object(["mode": .string(mode.exec)])])])])])])
        let raw = String(decoding: try JSONEncoder().encode(change), as: UTF8.self)
        let result = try await call("config.patch", ["baseHash": .string(hash), "response": .string("summary"),
                                                     "raw": .string(raw)]).object
        // The page reads the setting back, so a limit on the computer that keeps another posture shows there.
        guard result?["ok"] == .boolean(true), result?["restartPending"] != .boolean(true) else {
            throw WorkspaceClientError.outcomeUnknown
        }
        return .object(["ok": .boolean(true)])
    }
}
