import Foundation

/// Keep the physical session ID separate from the routing key. A reset can
/// change the former while retaining the latter. Refuse stale mutations.
@MainActor
final class OpenClawSession {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]
    let id: String
    let profile: String
    let key: String
    var row: Object
    var attached = false
    var runs = Set<String>()
    var acceptedRun: String?
    var lastCompletedRun: String?
    var partial: [String: String] = [:]
    var said: [String: OpenClawRunText] = [:]
    /// Runs of the messages this adapter sent into a busy chat (steers, queued messages) that the
    /// Gateway has not taken yet, oldest first. It lists each beside the working run until then.
    /// A chat opened while it works starts with the runs the Gateway lists (`open`).
    var waiting: [String] = []
    /// The app was told the next waiting message's turn began, before that run sent a frame.
    var announced = false
    var announcedCheck: Task<Void, Never>?
    /// Answers that came under a run of their own while another run worked, kept for when it ends.
    var asides: [Object] = []
    /// Runs of commands the adapter sent for the app (a compaction asked for from a menu). Their answers
    /// go to the request that waits for them and are no turn of the chat.
    var commands = Set<String>()
    var commandAnswers: [String: Object] = [:]
    var commandWaits: [String: CheckedContinuation<Object, any Error>] = [:]
    /// Tool Search's `dispatch_action` calls under way, each with the tool it runs.
    var dispatched: [String: String] = [:]
    /// A name is being found for the chat.
    var naming = false
    var usageCheck: Task<Void, Never>?
    var staged: [OpenClawAttachment] = []
    var sequence = 0
    var events: [Object] = []
    var replayBytes = 0

    init(id: String, profile: String, key: String, row: Object) {
        self.id = id
        self.profile = profile
        self.key = key
        self.row = row
    }

    var running: Bool { acceptedRun != nil || !runs.isEmpty || announced || row["hasActiveRun"]?.boolean == true }
    static func isBotChatKey(_ key: String) -> Bool {
        key.range(of: #":bighelp:bot-chat(-[1-9][0-9]{0,5})?$"#, options: .regularExpression) != nil
    }
    var canonical: Bool {
        Self.isBotChatKey(key) && row["archived"] != .boolean(true) &&
            !["bighelp-retired", "bighelp-hidden"].contains(row["category"]?.string ?? "")
    }
    var hidden: Bool { canonical || row["category"] == .string("bighelp-hidden") }
    var title: String {
        if canonical { return "Bot Chat" }
        return row["label"]?.string ?? row["displayName"]?.string ?? row["derivedTitle"]?.string ?? "New chat"
    }
    var summary: Object {
        let updated = row["updatedAt"]?.number ?? 0
        var result: Object = [
            "id": .string(id), "session_key": .string(id), "profile": .string(profile),
            "title": .string(title), "source": .string("bighelp"), "is_active": .boolean(running),
            "hidden": .boolean(hidden), "pinned": row["pinned"] ?? .boolean(false),
            "archived": row["archived"] ?? .boolean(false), "unread": row["unread"] ?? .boolean(false),
            "started_at": .number((row["createdAt"]?.number ?? updated) / 1000),
            "last_active": .number((row["lastActivityAt"]?.number ?? updated) / 1000)
        ]
        result["preview"] = row["lastMessagePreview"]
        result["cwd"] = row["workspaceDir"] ?? row["spawnedCwd"] ?? row["cwd"] ?? row["sessionRoot"]
        result["model"] = row["model"]
        result["message_count"] = row["messageCount"] ?? row["hasMessages"]?.boolean.map { .integer($0 ? 1 : 0) }
        return result
    }

    func snapshot(omitted: Bool) -> JSON {
        var info: Object = [
            "profile_name": .string(profile), "stored_session_id": .string(id),
            "running": .boolean(running), "title": .string(title),
            "service_tier": .string(row["effectiveFastMode"]?.boolean == true ? "priority" : "normal")
        ]
        info["model"] = row["model"]
        info["provider"] = row["modelProvider"]
        info["cwd"] = summary["cwd"]
        let level = row["thinkingLevel"]?.string ?? row["thinkingDefault"]?.string ?? ""
        info["reasoning_effort"] = .string(level == "off" ? "none" : level)
        info["usage"] = usage().map(JSON.object)
        var result: Object = [
            "session_id": .string(id), "session_key": .string(id), "stored_session_id": .string(id),
            "info": .object(info), "running": .boolean(running), "messages": .array([]),
            "messages_omitted": .boolean(omitted)
        ]
        if !omitted { result["message_count"] = .integer(0) }
        return .object(result)
    }

    /// The chat's context use in Hermes' words, from the Gateway's own count: what its last request to the
    /// model took of the model's window. The Gateway does not know it before a first reply or after a
    /// compaction made by command; `known` is what the compaction itself reported then.
    func usage(used known: Int? = nil) -> Object? {
        let counted = row["totalTokensFresh"] == .boolean(true) ? row["totalTokens"]?.integer : nil
        guard let window = row["contextTokens"]?.integer, window > 0, let used = counted ?? known, used >= 0 else {
            return nil
        }
        var usage: Object = ["context_used": .integer(used), "context_max": .integer(window),
            "context_percent": .integer(min(100, Int((Double(used) / Double(window) * 100).rounded())))]
        usage["model"] = row["model"]
        usage["compressions"] = row["compactionCount"]
        return usage
    }

    var usage: Object? { usage() }

    /// A chat's name from its first message, as Hermes' instant title is made: the first line that says
    /// something, cut at a word. A command or a message that is only a file names nothing.
    static func derivedTitle(_ text: String) -> String? {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        guard let line = lines.first(where: { line in
            !line.isEmpty && !line.hasPrefix("@file:") && !line.hasPrefix("@image:")
                && line.wholeMatch(of: /\[(File|Video|Image) attached[^\]]*\]/) == nil
        }), !line.hasPrefix("/"), !line.hasPrefix("!") else { return nil }
        guard line.count > 48 else { return line }
        let cut = line.prefix(48)
        let words = cut.lastIndex(of: " ").map { cut[..<$0] }
        let kept = words.map { $0.count > 24 ? $0 : cut } ?? cut
        return kept.trimmingCharacters(in: CharacterSet(charactersIn: " ,.;:—-")) + "…"
    }
}

extension OpenClawGateway {
    @discardableResult
    func remember(_ row: Object, profile: String) throws -> OpenClawSession {
        guard let key = row["key"]?.string, !key.isEmpty, key.utf8.count <= 512,
              let id = row["sessionId"]?.string, !id.isEmpty, id.utf8.count <= 512,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [45, 95].contains($0) }) else {
            throw DirectHermesError.invalidResponse
        }
        let session = sessions[id] ?? OpenClawSession(id: id, profile: profile, key: key, row: row)
        guard session.profile == profile, session.key == key else { throw DirectHermesError.identityChanged }
        if let replaced = keyIndex[key], replaced != id { sessions[replaced] = nil }
        var current = live(row)
        current["sessionRoot"] = row["sessionRoot"] ?? session.row["sessionRoot"]
        session.row = current
        sessions[id] = session
        keyIndex[key] = id
        if session.canonical { workspace.canonicalSessions[profile] = id }
        return session
    }

    func refresh(_ session: OpenClawSession) async throws {
        let reply = try await call("sessions.describe", ["key": .string(session.key)])
        guard let row = reply.object?["session"]?.object, row["sessionId"]?.string == session.id,
              row["key"]?.string == session.key, sessions[session.id] === session else {
            throw DirectHermesError.rpcRejected(code: 4001)
        }
        var current = live(row)
        current["sessionRoot"] = row["sessionRoot"] ?? session.row["sessionRoot"]
        session.row = current
    }

    /// The Gateway's list and describe replies can name a run as active for a moment after its end
    /// reached this socket. Nothing would end it here a second time, so what was seen ending wins.
    func live(_ row: Object) -> Object {
        guard let listed = row["activeRunIds"]?.array,
              listed.contains(where: { $0.string.map(ended.contains) ?? false }) else { return row }
        var row = row
        let active = listed.filter { !($0.string.map(ended.contains) ?? false) }
        row["activeRunIds"] = .array(active)
        if active.isEmpty { row["hasActiveRun"] = .boolean(false) }
        return row
    }

    func finished(_ run: String) {
        ended.append(run)
        if ended.count > 64 { ended.removeFirst() }
    }

    /// Hermes names a new chat from its first message. The Gateway names only the chats its own apps make,
    /// so a chat made here stayed "New chat". Its name is the Gateway's own title for the message where the
    /// Gateway has a small model for such work, else the message's first line.
    func name(_ session: OpenClawSession, after text: String) {
        guard !session.naming, session.key.contains(":bighelp:"), !OpenClawSession.isBotChatKey(session.key),
              session.row["label"]?.string == nil, session.row["displayName"]?.string == nil,
              methods.contains("sessions.patch"), let derived = OpenClawSession.derivedTitle(text) else { return }
        session.naming = true
        Task { @MainActor [weak self, weak session] in
            defer { session?.naming = false }
            guard let self, let session else { return }
            var title = derived
            let agent = session.key.split(separator: ":").dropFirst().first.map(String.init) ?? ""
            if methods.contains("sessions.title.prepare"), !agent.isEmpty,
               let written = (try? await call("sessions.title.prepare", ["agentId": .string(agent),
                    "message": .string(String(text.prefix(1_000)))]))?.object?["title"]?.string?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
               !written.isEmpty, written.count <= 120, !written.contains(where: \.isNewline) {
                title = written
            }
            // A chat's name is its label, which an agent may use once: a chat that starts as another did
            // gets a number.
            let used = Set(sessions.values.filter { $0.profile == session.profile }.compactMap { $0.row["label"]?.string })
            var number = 1
            for _ in 0..<4 {
                while used.contains(number == 1 ? title : "\(title) \(number)") { number += 1 }
                let label = number == 1 ? title : "\(title) \(number)"
                guard sessions[session.id] === session, session.row["label"]?.string == nil else { return }
                do {
                    let reply = try await call("sessions.patch", ["key": .string(session.key),
                        "expectedSessionId": .string(session.id), "label": .string(label)])
                    guard reply.object?["ok"]?.boolean == true, sessions[session.id] === session else { return }
                    session.row["label"] = .string(label)
                    if session.attached { publish?([session.event("session.title", ["title": .string(label)])]) }
                    return
                } catch DirectHermesError.rpcRejected(_, let refusal) where refusal.text?.hasPrefix("label already in use") == true {
                    number += 1
                } catch {
                    return
                }
            }
        }
    }

    /// The Gateway counts a reply's tokens on the chat's row, not in its frames, and its rows lag its
    /// frames. So the row is read a moment after a reply ends, and the app gets the count as Hermes sends
    /// one: with `session.info`.
    func meter(_ session: OpenClawSession) {
        guard let delay = usageRefreshDelay, methods.contains("sessions.describe") else { return }
        session.usageCheck?.cancel()
        session.usageCheck = Task { @MainActor [weak self, weak session] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, let session, sessions[session.id] === session, session.attached,
                  !session.running, (try? await refresh(session)) != nil, !session.running else { return }
            let events = inform(session)
            if !events.isEmpty { publish?(events) }
        }
    }

    func inform(_ session: OpenClawSession, used: Int? = nil) -> [Wire] {
        guard let usage = session.usage(used: used) else { return [] }
        return [session.event("session.info", ["running": .boolean(session.running), "stored_session_id": .string(session.id),
            "profile_name": .string(session.profile), "usage": .object(usage)])]
    }

    func resolve(id: String, profile: String?) async throws -> OpenClawSession {
        if sessions[id] == nil, let profile { _ = try await inventory(profile) }
        guard let session = sessions[id], profile == nil || profile == session.profile else {
            throw DirectHermesError.rpcRejected(code: 4001, message: HermesRefusalMessage("not_found", openClaw: true))
        }
        return session
    }

    func create(_ params: Object, parent: OpenClawSession? = nil, side: Bool = false) async throws -> JSON {
        let profile = params["profile"]?.string ?? parent?.profile ?? "default"
        let agent = try await workspace.agentID(profile)
        let intent = params["idempotency_key"]?.string ?? params["request_id"]?.string ?? UUID().uuidString
        guard let uuid = UUID(uuidString: intent) else { throw DirectHermesError.invalidResponse }
        let canonical = params["hidden"]?.boolean == true && params["title"]?.string == "Bot Chat"
        let namespace = side ? "bighelp-side" : "bighelp"
        let prefix = "agent:\(agent):\(namespace):"
        var key = prefix + uuid.uuidString.lowercased()
        if canonical {
            // Use the same key on every device until the user retires that
            // chat. Never create over a previous chat's durable transcript.
            let chats = try await inventory(profile)
            if let existing = chats.first(where: \.canonical) {
                existing.attached = true
                return existing.snapshot(omitted: true)
            }
            let used = Set(chats.map(\.key))
            key = prefix + "bot-chat"
            var index = 0
            while used.contains(key) {
                index += 1
                key = prefix + "bot-chat-\(index)"
            }
        }
        var request: Object = ["key": .string(key), "agentId": .string(agent), "idempotencyKey": .string(intent)]
        request["displayName"] = params["title"]
        request["cwd"] = params["cwd"]
        request["fastMode"] = params["fast"]
        if let level = (params["reasoning_effort"] ?? params["reasoning"])?.string {
            request["thinkingLevel"] = .string(level == "none" ? "off" : level)
        }
        if let model = params["model"]?.string {
            request["model"] = .string((params["provider"]?.string.map { $0 + "/" } ?? "") + model)
        }
        if let parent {
            request["parentSessionKey"] = .string(parent.key)
            request["fork"] = .boolean(true)
            // The controller may be finishing cleanup after sending the final
            // text. The branch path verifies the copied prefix before use.
            if !side { request["forkFrom"] = .string("last-completed") }
        }
        guard let created = try await call("sessions.create", request).object,
              created["ok"]?.boolean == true, created["key"]?.string == key,
              var row = created["entry"]?.object, let id = created["sessionId"]?.string,
              row["sessionId"]?.string == id else { throw DirectHermesError.invalidResponse }
        row["key"] = .string(key)
        row["model"] = created["resolved"]?.object?["model"]
        row["modelProvider"] = created["resolved"]?.object?["modelProvider"]
        let session = try remember(row, profile: profile)
        session.attached = !side
        return session.snapshot(omitted: false)
    }

    /// Filter before applying Bighelp's offsets. Never include another bot's
    /// sessions, background workers, or a messaging channel's conversations.
    func inventory(_ profile: String) async throws -> [OpenClawSession] {
        let agent = try await workspace.agentID(profile)
        var result: [OpenClawSession] = []
        var seen = Set<String>()
        var offset = 0
        repeat {
            let envelope = try await call("sessions.list", [
                "agentId": .string(agent), "limit": .integer(200), "offset": .integer(offset),
                "archived": .string("all"), "includeLastMessage": .boolean(true)
            ]).object
            guard let rows = envelope?["sessions"]?.array, rows.count <= 200 else {
                throw DirectHermesError.invalidResponse
            }
            for entry in rows {
                guard let row = entry.object, row["agentId"]?.string == agent,
                      let key = row["key"]?.string, key.hasPrefix("agent:\(agent):"),
                      !key.hasPrefix("agent:\(agent):bighelp-side:"),
                      !key.hasPrefix("agent:\(agent):bighelp-room:"),
                      row["kind"]?.string == "direct", row["isBackground"]?.boolean != true,
                      row["isDock"]?.boolean != true, row["sessionId"]?.string != nil,
                      key.hasPrefix("agent:\(agent):bighelp:") || row["createdVia"]?.string == "operator"
                        || row["isMain"]?.boolean == true,
                      seen.insert(key).inserted else { continue }
                result.append(try remember(row, profile: profile))
            }
            if envelope?["hasMore"]?.boolean != true { break }
            guard let next = envelope?["nextOffset"]?.integer, next > offset, next < 10_000 else {
                throw DirectHermesError.messageTooLarge
            }
            offset = next
        } while true
        workspace.canonicalSessions[profile] = result.first(where: \.canonical)?.id
        return result
    }

    func list(_ method: String, _ params: Object) async throws -> JSON {
        let profile = params["profile"]?.string ?? "default"
        let list: [OpenClawSession]
        if method == "session.active_list" {
            // Every profile sharing this physical socket, never another device's
            // unclaimed activity or a background run.
            list = sessions.values.filter { $0.attached && (params["profile"] == nil || $0.profile == profile) }
                .sorted { $0.id < $1.id }
        } else {
            list = try await inventory(profile)
        }
        if method == "session.most_recent" {
            return .object(["session_id": list.first(where: { !$0.hidden && $0.row["archived"] != .boolean(true) }).map { .string($0.id) } ?? .null])
        }
        if method == "session.active_list" {
            let rows = list.map { session -> JSON in
                let summary = session.summary
                return .object(["id": .string(session.id), "session_key": .string(session.id),
                    "title": .string(session.title), "preview": .string(summary["preview"]?.string ?? ""),
                    "started_at": summary["started_at"] ?? .null, "last_active": summary["last_active"] ?? .null,
                    "message_count": summary["message_count"]?.integer.map(JSON.integer) ?? .integer(0),
                    "model": .string(summary["model"]?.string ?? ""),
                    "status": .string(session.running ? "working" : "idle"),
                    "current": .boolean(params["current_session_id"]?.string == session.id)])
            }
            return .object(["sessions": .array(rows)])
        }
        let title = params["title"]?.string
        let matches = list.filter {
            (!$0.hidden || params["include_hidden"]?.boolean == true) &&
                (title == nil || (title == "Bot Chat" ? $0.canonical : $0.title == title))
        }
        return .object(["sessions": .array(matches.dropFirst(max(0, params["offset"]?.integer ?? 0))
            .prefix(max(0, params["limit"]?.integer ?? 200)).map { .object($0.summary) })])
    }

    func edit(_ session: OpenClawSession, fields: Object, delete: Bool = false) async throws -> JSON {
        let id = session.id
        guard fields["expected_revision"] == nil, fields["expected_generation"] == nil else {
            throw DirectHermesError.rpcRejected(code: 4090)
        }
        var patch: Object = ["key": .string(session.key), "expectedSessionId": .string(id)]
        if delete {
            let reply = try await call("sessions.delete", patch)
            guard reply.object?["deleted"]?.boolean == true else { throw DirectHermesError.invalidResponse }
            keyIndex[session.key] = nil
            sessions[id] = nil
            if session.canonical { workspace.canonicalSessions[session.profile] = nil }
            return .object(["ok": .boolean(true), "deleted": .string(id), "session_id": .string(id)])
        }
        if fields["hidden"] != nil || fields["archived"] != nil {
            try await refresh(session)
            let requested = fields["hidden"]?.boolean
            let restoring = fields["archived"] == .boolean(false)
            let retiring = session.canonical && (requested == false || fields["archived"] == .boolean(true))
            let retiredKey = OpenClawSession.isBotChatKey(session.key) && (!session.canonical || retiring)
            let hide = requested == true && !session.canonical && !retiredKey
            if retiring || (requested != nil && requested != session.hidden) || (restoring && retiredKey) {
                // Preserve categories managed by other clients.
                if let category = session.row["category"]?.string,
                   !["bighelp-hidden", "bighelp-retired"].contains(category) {
                    throw DirectHermesError.rpcRejected(code: 4090)
                }
                patch["category"] = hide ? .string("bighelp-hidden") : retiredKey ? .string("bighelp-retired") : .null
            }
        }
        if let title = fields["title"]?.string, title != session.title {
            guard !session.canonical else { throw DirectHermesError.rpcRejected(code: 4030) }
            patch["label"] = .string(title)
        }
        for key in ["pinned", "unread", "archived"] { patch[key] = fields[key] }
        if patch.count > 2 {
            let reply = try await call("sessions.patch", patch)
            guard reply.object?["ok"]?.boolean == true else { throw DirectHermesError.invalidResponse }
            try await refresh(session)
            for field in ["category", "pinned", "unread", "archived"] {
                if let expected = patch[field], (session.row[field] ?? .null) != expected {
                    throw DirectHermesError.rpcRejected(code: 4090)
                }
            }
            if !session.canonical && workspace.canonicalSessions[session.profile] == id {
                workspace.canonicalSessions[session.profile] = nil
            }
        }
        var result = session.summary
        result["ok"] = .boolean(true)
        result["session_id"] = .string(id)
        result["pending"] = .boolean(false)
        return .object(result)
    }

    private func search(_ candidates: [OpenClawSession], profile: String, query: String, limit: Int) async throws -> JSON {
        guard !query.isEmpty, query.utf8.count <= 4096 else { throw WorkspaceClientError.invalidRequest }
        var snippets: [String: String] = [:]
        if methods.contains("sessions.search"), !candidates.isEmpty {
            let agent = try await workspace.agentID(profile)
            for start in stride(from: 0, to: candidates.count, by: 200) {
                let batch = candidates.dropFirst(start).prefix(200)
                let keys = Dictionary(uniqueKeysWithValues: batch.map { ($0.key, $0.id) })
                let response = try await call("sessions.search", [
                    "agentId": .string(agent), "query": .string(query), "limit": .integer(min(25, limit)),
                    "sessionKeys": .array(batch.map { .string($0.key) })
                ])
                guard let hits = response.object?["results"]?.array, hits.count <= min(25, limit) else {
                    throw DirectHermesError.invalidResponse
                }
                // A key may have been reset between inventory and the search.
                for hit in hits {
                    guard let fields = hit.object, let key = fields["sessionKey"]?.string,
                          let id = fields["sessionId"]?.string, keys[key] == id, keyIndex[key] == id,
                          snippets[id] == nil, let snippet = fields["snippet"]?.string else { continue }
                    snippets[id] = String(snippet.prefix(2000))
                }
                if snippets.count >= limit { break }
            }
        }
        var results: [JSON] = []
        for session in candidates {
            guard let current = sessions[session.id], session === current, !current.hidden,
                  snippets[session.id] != nil || session.title.localizedCaseInsensitiveContains(query) ||
                    session.row["lastMessagePreview"]?.string?.localizedCaseInsensitiveContains(query) == true else { continue }
            var row = session.summary
            row["snippet"] = snippets[session.id].map(JSON.string) ?? row["preview"]
            results.append(.object(row))
            if results.count == limit { break }
        }
        return .object(["results": .array(results)])
    }

    func catalog(_ request: DirectHermesHTTPRequest) async throws -> JSON {
        var q = request.body ?? [:]
        for item in request.query { q[item.name] = item.value.map(JSON.string) }
        let profile = q["profile"]?.string ?? "default"
        let parts = request.path.split(separator: "/").map(String.init)
        let offset = max(0, Int(q["offset"]?.string ?? "") ?? 0)
        let limit = max(1, min(500, Int(q["limit"]?.string ?? "") ?? 100))
        if request.method == .get, parts.count == 2 || parts.last == "search" {
            let rows = try await inventory(profile).filter { session in
                if session.hidden { return false }
                let archived = session.row["archived"]?.boolean == true
                switch q["archived"]?.string {
                case "include": break
                case "only": if !archived { return false }
                default: if archived { return false }
                }
                if let prefix = q["cwd_prefix"]?.string, session.summary["cwd"]?.string?.hasPrefix(prefix) != true { return false }
                return true
            }.sorted { lhs, rhs in
                let date = q["order"]?.string == "created" ? "createdAt" : "updatedAt"
                return (lhs.row[date]?.number ?? 0) > (rhs.row[date]?.number ?? 0)
            }
            if parts.last == "search" {
                return try await search(rows, profile: profile, query: q["q"]?.string ?? "", limit: min(limit, 100))
            }
            let page = rows.dropFirst(offset).prefix(limit).map { JSON.object($0.summary) }
            return .object(["sessions": .array(page), "total": .integer(rows.count),
                            "offset": .integer(offset), "limit": .integer(limit)])
        }
        guard parts.count == 3 || parts.count == 4 else { throw DirectHermesError.rpcRejected(code: -32601) }
        if parts.count == 4, parts[3] == "messages", request.method == .get, helpers[parts[2]] != nil {
            return try await subagentPage(parts[2], profile: profile, limit: limit, offset: offset)
        }
        let session: OpenClawSession
        if request.method == .get, let run = workspace.scheduledRun(sessionID: parts[2], profile: profile) {
            if parts.count == 3 { return .object(run.row) }
            session = OpenClawSession(id: parts[2], profile: profile, key: run.key, row: run.row)
        } else {
            session = try await resolve(id: parts[2], profile: profile)
        }
        if parts.count == 3 {
            switch request.method {
            case .get: try await refresh(session); return .object(session.summary)
            case .patch, .delete: return try await edit(session, fields: q, delete: request.method == .delete)
            default: throw DirectHermesError.rpcRejected(code: -32601)
            }
        }
        guard request.method == .get else { throw DirectHermesError.rpcRejected(code: -32601) }
        switch parts[3] {
        case "messages":
            let order = q["order"]?.string ?? "oldest"
            let all = try await history(session, latest: order == "latest" ? min(offset, 50_000) + limit : nil)
            let start = min(offset, all.count)
            let end = min(start + limit, all.count)
            let rows = order == "latest" ? all[(all.count - end)..<(all.count - start)] : all[start..<end]
            return .object(["session_id": .string(session.id), "profile": .string(profile), "messages": .array(Array(rows)),
                "pagination": .object(["limit": .integer(limit), "order": .string(order),
                                       "offset": .integer(offset), "returned": .integer(rows.count)])])
        case "export":
            var result = session.summary
            result["messages"] = .array(try await history(session))
            return .object(result)
        default: throw DirectHermesError.rpcRejected(code: -32601)
        }
    }
}
