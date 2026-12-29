import Foundation

extension OpenClawSession {
    func event(_ type: String, _ payload: Object = [:]) -> DirectHermesWire.Message {
        sequence += 1
        let params: Object = ["type": .string(type), "session_id": .string(id),
                              "payload": .object(payload), "seq": .integer(sequence)]
        // A bounded, socket-local replay ring. A gap means the app must reload
        // durable history. Never claim continuity across two Gateway sockets.
        let size = (try? JSONEncoder().encode(params).count) ?? 2_097_152
        while !events.isEmpty && (events.count >= 512 || replayBytes + size > 2_097_152) {
            replayBytes -= (try? JSONEncoder().encode(events.removeFirst()).count) ?? 0
        }
        if size <= 2_097_152 {
            events.append(params)
            replayBytes += size
        }
        return .event(.init(type: type, sessionID: id, payload: payload, sequence: sequence, parameters: params))
    }

    func replay(_ params: Object, epoch: String, openRequests: [JSON] = []) -> JSON {
        let last = params["last_seen"]?.integer ?? 0
        let first = events.first?["seq"]?.integer ?? sequence + 1
        let changed = params["replay_epoch"]?.string.map { $0 != epoch } ?? false
        let gap = changed || last < first - 1 || last > sequence
        let pending = events.compactMap { ($0["seq"]?.integer ?? 0) > last ? JSON.object($0) : nil }
        return .object(["epoch": .string(epoch), "latest_seq": .integer(sequence),
            "events": .array(pending), "count": .integer(pending.count),
            "truncated": .boolean(gap), "open_requests": .array(openRequests)])
    }
}

extension OpenClawGateway {
    static func text(_ value: JSON?) -> String {
        if let text = value?.string { return text }
        return (value?.array ?? []).compactMap { part -> String? in
            guard part.object?["type"]?.string == "text" else { return nil }
            return part.object?["text"]?.string
        }.joined(separator: "\n")
    }

    func activity(_ name: String, _ payload: Object) throws -> [Wire] {
        guard let key = payload["sessionKey"]?.string, let run = payload["runId"]?.string else { return [] }
        if key.contains(":subagent:") {
            return helperActivity(name, payload, key: key, run: run)
        }
        let state = payload["state"]?.string
        let terminal = ["final", "error", "aborted"].contains(state ?? "")
        if let task = sideTasks[key] {
            guard name == "chat", terminal, run == task.run, sessions[task.child.id] === task.child,
                  payload["sessionId"]?.string.map({ $0 == task.child.id }) ?? true else { return [] }
            sideTasks[key] = nil
            guard sessions[task.session.id] === task.session, task.session.attached else { return [] }
            let text = Self.text(payload["message"]?.object?["content"])
            return [task.session.event(task.kind + ".complete", [
                "task_id": .string(run), "question": .string(task.question),
                "text": .string(state == "final" ? text : "OpenClaw did not complete this request.")
            ])]
        }
        guard let id = keyIndex[key], let session = sessions[id], session.attached,
              payload["sessionId"]?.string.map({ $0 == id }) ?? true else { return [] }
        // Assistant text is also sent over chat. Consuming both duplicates it.
        guard name == "chat" || payload["stream"]?.string == "tool" else { return [] }
        if payload["sessionId"]?.string == id { session.own(run) }
        guard session.owns(run), session.heldEvents[run] == nil else {
            try hold(name, payload, run: run, session: session)
            return []
        }
        session.own(run)
        var events: [Wire] = []
        if name == "agent" {
            guard let tool = payload["data"]?.object,
                  let toolID = tool["toolCallId"]?.string, let phase = tool["phase"]?.string else { return [] }
            var p: Object = ["tool_id": .string(toolID)]
            p["name"] = tool["name"]
            p["args"] = tool["args"]
            p["result"] = tool["result"] ?? tool["partialResult"]
            if tool["isError"]?.boolean == true { p["status"] = .string("failed") }
            return [session.event(phase == "start" ? "tool.start" : phase == "result" ? "tool.complete" : "tool.progress", p)]
        }
        guard state == "delta" || state == "status" || terminal else { return [] }
        if session.runs.insert(run).inserted { events.append(session.event("message.start")) }
        let snapshot = payload["message"]?.object?["content"]
        let previous = session.partial[run] ?? ""
        if state == "delta" {
            let delta = payload["deltaText"]?.string ?? ""
            let full = snapshot.map { Self.text($0) } ?? (payload["replace"]?.boolean == true ? delta : previous + delta)
            guard full.utf8.count <= 1_048_576 else { throw DirectHermesError.messageTooLarge }
            session.partial[run] = full
            // The app's deltas append only. An authoritative replacement is
            // reconciled by the final snapshot and must not append stale text.
            if full.hasPrefix(previous), full != previous {
                events.append(session.event("message.delta", ["text": .string(String(full.dropFirst(previous.count)))]))
            }
        } else if terminal {
            if session.acceptedRun == run { session.acceptedRun = nil }
            session.lastCompletedRun = run
            session.runs.remove(run)
            session.partial[run] = nil
            var text = snapshot.map { Self.text($0) } ?? previous
            if state == "final" {
                text = artifactText(text, message: payload["message"]?.object, session: session, run: run)
            }
            var result: Object = ["text": .string(text)]
            if state == "error" {
                result["status"] = .string("failed")
                result["error"] = .string("OpenClaw could not finish this turn.")
            } else if state == "aborted" { result["status"] = .string("interrupted") }
            events.append(session.event("message.complete", result))
            session.row["hasActiveRun"] = .boolean(!session.runs.isEmpty)
            events.append(session.event("session.info", [
                "running": .boolean(session.running), "stored_session_id": .string(id), "profile_name": .string(session.profile)
            ]))
        }
        return events
    }

    /// The Gateway's chat and tool events name the routing key, never the conversation, and a reset keeps
    /// the key. So ask once per new run which conversation the key leads to, and hold the run's events
    /// until the answer. A run this app started is already known.
    private func hold(_ name: String, _ payload: Object, run: String, session: OpenClawSession) throws {
        // As with any gap in the stream, a new connection reads the saved history instead.
        guard session.heldEvents.values.reduce(0, { $0 + $1.count }) < 512 else {
            throw DirectHermesError.disconnected(outcomeUnknown: true)
        }
        session.heldEvents[run, default: []].append((name, payload))
        guard session.checkingRuns.insert(run).inserted else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let current = await isCurrent(session)
            session.checkingRuns.remove(run)
            // Without an answer the events wait, and the run's next event asks again.
            guard let current else { return }
            let held = session.heldEvents.removeValue(forKey: run) ?? []
            guard current, sessions[session.id] === session, session.attached else { return }
            session.own(run)
            for event in held {
                guard let messages = try? activity(event.name, event.payload) else { return }
                publish?(messages)
            }
        }
    }

    func turn(_ session: OpenClawSession, method: String, params: Object) async throws -> JSON {
        let target: Object = ["sessionKey": .string(session.key), "sessionId": .string(session.id)]
        if method == "session.interrupt" {
            // Never use a key-only abort. That stops other runs, including
            // a new conversation that replaced this physical session.
            let active = session.row["activeRunIds"]?.array ?? []
            let observed = session.runs.count == 1 ? session.runs.first : session.acceptedRun
            guard let run = observed ?? (active.count == 1 ? active.first?.string : nil) else {
                throw DirectHermesError.rpcRejected(code: 4004)
            }
            var stop = target
            stop["runId"] = .string(run)
            let reply = try await call("chat.abort", stop)
            guard reply.object?["aborted"]?.boolean == true else { throw DirectHermesError.rpcRejected(code: 4004) }
            return .object(["status": .string("interrupted")])
        }
        guard canSend else { throw DirectHermesError.rpcRejected(code: 4030) }
        guard admitting.insert(session.id).inserted else { throw DirectHermesError.rpcRejected(code: 4090) }
        defer { admitting.remove(session.id) }
        var text = params["text"]?.string ?? ""
        if method == "slash.exec" { text = params["command"]?.string ?? "" }
        if method == "command.dispatch", let name = params["name"]?.string {
            text = "/" + name + (params["arg"]?.string.map { " " + $0 } ?? "")
        }
        let nonce = params["submission_id"]?.string ?? UUID().uuidString.lowercased()
        if method == "prompt.btw" {
            // A companion answer is separate from the transcript. Return its
            // handle now and deliver its result to the same attached chat.
            guard !text.isEmpty, text.utf8.count <= 65_536, questions.count < 16,
                  methods.contains("sessions.companion.ask") else { throw DirectHermesError.rpcRejected(code: 4002) }
            try await refresh(session)
            let question = text
            questions.insert(nonce)
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { questions.remove(nonce) }
                let response = try? await call("sessions.companion.ask", [
                    "sessionKey": .string(session.key), "question": .string(question)])
                guard sessions[session.id] === session, session.attached else { return }
                let answer = response?.object?["answer"]?.string ?? "OpenClaw could not answer this question."
                publish?([session.event("btw.complete", ["text": .string(answer), "task_id": .string(nonce),
                                                          "question": .string(question)])])
            }
            return .object(["task_id": .string(nonce)])
        }
        if method == "session.steer" {
            return try await steer(session, text: text, nonce: nonce)
        }
        var request = target
        request["expectedSessionId"] = .string(session.id)
        request["idempotencyKey"] = .string(nonce)
        let side = method == "prompt.background"
        var unconfirmedSide: String?
        defer {
            if let key = unconfirmedSide { sideTasks[key] = nil }
        }
        if side {
            guard sideTasks.count < 16 else { throw DirectHermesError.tooManyRequests }
            let created = try await create(["profile": .string(session.profile)], parent: session, side: true)
            guard let id = created.object?["session_id"]?.string, let fork = sessions[id] else {
                throw DirectHermesError.invalidResponse
            }
            request["sessionKey"] = .string(fork.key)
            request["sessionId"] = .string(id)
            request["expectedSessionId"] = .string(id)
            unconfirmedSide = fork.key
            sideTasks[fork.key] = (session, fork, nonce, "background", text)
        } else if method == "prompt.submit" {
            let files = session.staged.filter { $0.submission == nonce }
            for file in files {
                if let ref = file.reference { text = text.replacingOccurrences(of: ref, with: "") }
            }
            if !files.isEmpty { request["attachments"] = .array(files.map(\.payload)) }
            session.staged.removeAll { $0.submission == nonce }
        }
        guard params["images"] == nil, text.utf8.count <= 1_048_576 else {
            throw DirectHermesError.rpcRejected(code: 4002)
        }
        request["message"] = .string(text)
        let busy = session.running
        // requireIdle requires an anchored leaf and forbids queueMode. Explicit
        // followup also protects an idle send against a concurrent interrupt.
        request["queueMode"] = .string(method == "session.redirect" ? "interrupt" : "followup")
        let receipt = try await call("chat.send", request)
        guard let run = receipt.object?["runId"]?.string,
              ["started", "in_flight", "ok"].contains(receipt.object?["status"]?.string ?? "") else {
            throw DirectHermesError.invalidResponse
        }
        if !side { session.own(run) }
        if side {
            if let key = unconfirmedSide, sideTasks[key] != nil { sideTasks[key]?.run = run }
            unconfirmedSide = nil
            return .object(["task_id": .string(run)])
        }
        if !busy, session.lastCompletedRun != run, receipt.object?["status"]?.string != "ok" {
            session.acceptedRun = run
        }
        if method == "session.redirect" { return .object(["status": .string("redirected"), "text": .string(text)]) }
        return .object(["status": .string(busy ? "queued" : "streaming")])
    }

    func history(_ session: OpenClawSession, latest: Int? = nil, includeEntryIDs: Bool = false) async throws -> [JSON] {
        var request: Object = ["sessionKey": .string(session.key),
                               "limit": .integer(200)]
        var pages: [[JSON]] = []
        var ids = Set<Int>()
        var bytes = 0
        var cursors = Set<String>()
        repeat {
            let page: Object?
            if let cron = try await workspace.scheduledHistory(sessionID: session.id, profile: session.profile,
                                                               key: session.key, cursor: request["cursor"]) {
                page = cron
            } else {
                page = try await call("chat.history", request).object
            }
            guard page?["sessionId"]?.string == session.id, page?["sessionKey"]?.string == session.key,
                  let messages = page?["messages"]?.array, page?["windowReset"]?.boolean != true else {
                throw DirectHermesError.invalidResponse
            }
            bytes += try JSONEncoder().encode(messages).count
            guard bytes <= 32 * 1_048_576, ids.count + messages.count <= 50_000 else {
                throw DirectHermesError.messageTooLarge
            }
            var rows: [JSON] = []
            for value in messages {
                guard let message = value.object, let role = message["role"]?.string,
                      let meta = message["__openclaw"]?.object, let seq = meta["seq"]?.integer,
                      seq > 0, ids.insert(seq).inserted, message["truncated"]?.boolean != true else {
                    throw DirectHermesError.invalidResponse
                }
                var row: Object = ["id": .integer(seq), "role": .string(role == "toolResult" ? "tool" : role),
                    "session_id": .string(session.id), "content": .string(Self.text(message["content"]))]
                if role == "assistant", !includeEntryIDs {
                    row["content"] = .string(artifactText(Self.text(message["content"]), message: message,
                                                          session: session, sequence: seq))
                }
                if let timestamp = message["timestamp"]?.number { row["timestamp"] = .number(timestamp / 1000) }
                if includeEntryIDs { row["entry_id"] = meta["id"] }
                row["tool_call_id"] = message["toolCallId"]
                row["tool_name"] = message["toolName"]
                let calls = (message["content"]?.array ?? []).compactMap { part -> JSON? in
                    guard let block = part.object, block["type"]?.string == "toolCall",
                          let name = block["name"]?.string, let id = block["id"]?.string else { return nil }
                    return .object(["id": .string(id), "function": .object(["name": .string(name),
                        "arguments": block["arguments"] ?? .object([:])])])
                }
                if !calls.isEmpty { row["tool_calls"] = .array(calls) }
                rows.append(.object(row))
            }
            pages.append(rows)
            if let latest, ids.count >= latest { break }
            guard let cursor = page?["olderCursor"]?.string else {
                if page?["hasMore"]?.boolean == true { throw DirectHermesError.invalidResponse }
                break
            }
            guard cursors.count < 500, cursors.insert(cursor).inserted else { throw DirectHermesError.invalidResponse }
            request["cursor"] = .string(cursor)
        } while true
        return pages.reversed().flatMap { $0 }
    }
}
