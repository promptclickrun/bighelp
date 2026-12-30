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

/// What one run said, model call by model call. A call ends with an empty replacement on the chat stream;
/// its text is the turn's answer or, when the run goes on (a tool, a steer), a message of its own, as
/// Hermes' `message.interim` is. The chat stream's deltas are throttled and can stop short of a call's
/// end, so the text is taken from the agent stream, which is not.
struct OpenClawRunText {
    private var item: String?
    private var heard = ""
    /// The run sent a file with its words (the Gateway's `mediaUrls`). Its `MEDIA:` line is in none of
    /// the text that streams, and the final names no file either.
    var sentFiles = false
    /// A finished call's text that has gone to the app only as deltas so far.
    var ended: String?
    /// Finished calls' texts the app has as messages of their own.
    var shown: [String] = []
    /// The run's own closing reply, once its lifecycle ended: nil for a silent one.
    var reply: String?
    var settled = false

    mutating func hear(_ data: [String: BighelpJSONValue]) {
        guard let id = data["itemId"]?.string, let delta = data["delta"]?.string else { return }
        if id != item {
            item = id
            heard = ""
        }
        if heard.utf8.count + delta.utf8.count <= 1_048_576 { heard += delta }
        if data["mediaUrls"]?.array?.isEmpty == false { sentFiles = true }
    }

    mutating func end(streamed: String) {
        ended = heard.hasPrefix(streamed) ? heard : streamed
    }

    /// The answer's text at the run's end. A `final` joins every call's text with blank lines, a queued
    /// message's `final` has no message at all, and an `aborted` has what streamed. When the last call
    /// added nothing, the answer is the last message the app already has (`isShown`).
    func answer(whole: String?, streamed: String, final: Bool) -> (text: String, isShown: Bool) {
        guard let whole else {
            let text = final && settled ? reply ?? "" : ended ?? streamed
            if text.isEmpty, let last = shown.last { return (last, true) }
            return (text, false)
        }
        guard !shown.isEmpty else { return (whole, false) }
        let earlier = shown.joined(separator: "\n\n")
        if whole == earlier { return (shown[shown.count - 1], true) }
        if whole.hasPrefix(earlier + "\n\n") { return (String(whole.dropFirst(earlier.count + 2)), false) }
        return (reply ?? ended ?? streamed, false)
    }
}

extension OpenClawSession {
    func hear(_ run: String, _ payload: Object) {
        guard runs.contains(run), let data = payload["data"]?.object else { return }
        switch payload["stream"]?.string {
        case "assistant": said[run, default: .init()].hear(data)
        case "lifecycle" where data["phase"]?.string == "end":
            let reply = data["terminalReply"]?.object
            said[run, default: .init()].settled = true
            said[run]?.reply = reply?["disposition"]?.string == "visible" ? reply?["text"]?.string : nil
        default: break
        }
    }

    /// The run goes on after a model call that said something: that text is a message of its own now.
    func seal(_ run: String) -> [DirectHermesWire.Message] {
        guard let text = said[run]?.ended else { return [] }
        said[run]?.ended = nil
        said[run]?.shown.append(text)
        return [event("message.interim", ["text": .string(text), "already_streamed": .boolean(true)])]
    }
}

extension OpenClawGateway {
    /// A bot asks another with `sessions_send`, and OpenClaw's guide has it name the other bot's chat by key
    /// (`agent:helper:main`) as often as the bot itself. The app reads who was asked from `agentId`, so the
    /// key of another bot's chat fills that in. One of the bot's own chats names nobody.
    func addressed(_ tool: JSON?, _ arguments: JSON?, by session: OpenClawSession) -> JSON? {
        guard tool == .string("sessions_send"), var fields = arguments?.object, fields["agentId"] == nil,
              let key = fields["sessionKey"]?.string?.split(separator: ":", maxSplits: 2), key.count == 3, key[0] == "agent",
              let own = session.key.split(separator: ":", maxSplits: 2).dropFirst().first,
              key[1].lowercased() != own.lowercased() else { return arguments }
        fields["agentId"] = .string(workspace.listedProfile(String(key[1])) ?? String(key[1]))
        return .object(fields)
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

    /// A failed run as Hermes ends a failed turn: `status: "error"`, the failure's account as the reply
    /// when the bot said nothing, and the advisory `error_surface` the app's failure card reads. The
    /// Gateway's failure reasons are Hermes' own names, but for a context that is too long.
    static func failure(_ payload: Object, said: String) -> Object {
        let detail = payload["errorDetail"]?.object ?? [:]
        let account = payload["errorMessage"]?.string.map { String($0.prefix(2_000)) }
            ?? "OpenClaw could not finish this turn."
        var code = detail["failoverReason"]?.string ?? payload["errorKind"]?.string
        if code == "context_length" { code = "context_overflow" }
        var surface: Object = [
            "layer": .string(["auth", "auth_permanent"].contains(code) ? "auth" : code == "billing" ? "billing"
                : detail["provider"] != nil ? "provider" : "gateway"),
            // The same request fails again for these, so the card offers another way out, not Try again.
            "retryable": .boolean(!["auth", "auth_permanent", "billing", "model_not_found", "context_overflow",
                                    "format"].contains(code))
        ]
        surface["code"] = code.map(JSON.string)
        surface["resets_at"] = detail["rateLimitResetAt"]?.number.map { .number($0 / 1000) }
        return ["status": .string("error"), "error": .string(account), "error_surface": .object(surface),
                "text": .string(said.isEmpty ? account : said)]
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
              payload["sessionId"]?.string.map({ $0 == id }) ?? true else {
            // Its row can still call it active when this socket opens the chat a moment later.
            if name == "chat", terminal { finished(run) }
            return []
        }
        // Tool, assistant and lifecycle frames all contribute to a reply. Check the owner
        // before any of them can change the transcript, even when the routing key survived a reset.
        guard name == "chat" || ["tool", "assistant", "lifecycle"].contains(payload["stream"]?.string ?? "") else { return [] }
        if payload["sessionId"]?.string == id || session.commands.contains(run) { session.own(run) }
        guard session.owns(run), session.heldEvents[run] == nil else {
            try hold(name, payload, run: run, session: session)
            return []
        }
        session.own(run)
        var events: [Wire] = []
        if session.commands.contains(run) {
            // The adapter's own command: its answer goes to the request that sent it, not into the chat.
            guard name == "chat", terminal else { return [] }
            finished(run)
            if let wait = session.commandWaits.removeValue(forKey: run) {
                wait.resume(returning: payload)
            } else {
                session.commandAnswers[run] = payload
            }
            return []
        }
        if name == "agent" {
            noteApprovalElsewhere(payload)
            // Assistant text is also sent over chat. Consuming both duplicates it.
            session.hear(run, payload)
            guard payload["stream"]?.string == "tool", let tool = payload["data"]?.object,
                  let toolID = tool["toolCallId"]?.string, let phase = tool["phase"]?.string else { return [] }
            // Tool Search runs a tool the model was not handed through `dispatch_action` and reports the
            // call and the tool inside it. That is one step, the tool's own, as it is on Hermes.
            if let outer = tool["parentToolCallId"]?.string, session.calls[outer]?.isDispatched == true { return [] }
            var p: Object = ["tool_id": .string(toolID)]
            if phase != "start", let known = session.calls[toolID] {
                p["name"] = .string(known.name)
            } else if var name = tool["name"]?.string {
                var arguments = tool["args"]
                var isDispatched = false
                if name == "dispatch_action", phase == "start", let inner = arguments?.object?["id"]?.string,
                   !inner.isEmpty, inner.utf8.count <= 128 {
                    name = inner
                    arguments = arguments?.object?["args"] ?? .object([:])
                    isDispatched = true
                }
                let call = OpenClawTool(name, arguments, details: tool["result"]?.object?["details"]?.object)
                p["name"] = .string(call.name)
                p["args"] = call.arguments
                if phase == "start" {
                    // A stopped call can have no result to end it.
                    if session.calls.count >= 1_024 { session.calls = [:] }
                    session.calls[toolID] = (call.name, isDispatched)
                }
            }
            if phase == "result" { session.calls[toolID] = nil }
            p["args"] = addressed(p["name"], p["args"], by: session)
            p["result"] = tool["result"] ?? tool["partialResult"]
            if p["name"] == .string("terminal"), let result = p["result"]?.object {
                p["result"] = OpenClawTool.commandResult(Self.text(result["content"]), details: result["details"]?.object,
                                                         failed: tool["isError"]?.boolean == true)
            }
            if tool["isError"]?.boolean == true {
                // A steer ends the wait for a running tool so the bot can read it. The tool did not fail.
                let steered = tool["result"]?.object?["details"]?.object?["reason"] == .string("user_steer")
                p["status"] = .string(steered ? "interrupted" : "failed")
            }
            if phase == "start" { events = session.seal(run) }
            return events + [session.event(phase == "start" ? "tool.start" : phase == "result" ? "tool.complete" : "tool.progress", p)]
        }
        guard state == "delta" || state == "status" || terminal else { return [] }
        if terminal, let settled = taken(session, run: run, payload) { return settled }
        if session.runs.insert(run).inserted {
            session.waiting.removeAll { $0 == run }
            // A waiting message's turn was announced when the reply before it ended.
            if !session.takeAnnounced() { events.append(session.event("message.start")) }
        }
        let snapshot = payload["message"]?.object?["content"]
        let previous = session.partial[run] ?? ""
        if state == "delta" {
            let delta = payload["deltaText"]?.string ?? ""
            let full = snapshot.map { Self.text($0) } ?? (payload["replace"]?.boolean == true ? delta : previous + delta)
            guard full.utf8.count <= 1_048_576 else { throw DirectHermesError.messageTooLarge }
            if full.isEmpty, !previous.isEmpty {
                session.said[run, default: .init()].end(streamed: previous)
            } else if !full.isEmpty {
                events += session.seal(run)
            }
            session.partial[run] = full
            // The app's deltas append only. An authoritative replacement is
            // reconciled by the final snapshot and must not append stale text.
            if full.hasPrefix(previous), full != previous {
                events.append(session.event("message.delta", ["text": .string(String(full.dropFirst(previous.count)))]))
            }
        } else if terminal {
            if session.acceptedRun == run { session.acceptedRun = nil }
            session.lastCompletedRun = run
            finished(run)
            session.runs.remove(run)
            events += prompts.end(systemRun: run, physicalID: id)
            session.partial[run] = nil
            let said = session.said.removeValue(forKey: run) ?? .init()
            let answer = said.answer(whole: snapshot.map { Self.text($0) }, streamed: previous, final: state == "final")
            var text = answer.isShown ? "" : answer.text
            if state == "final" {
                text = artifactText(text, message: payload["message"]?.object, session: session, run: run,
                                    sent: said.sentFiles && !answer.isShown)
            }
            var result: Object = ["text": .string(text)]
            // The last call said nothing new: the answer is the message the app already has.
            if answer.isShown, state == "final", text.isEmpty {
                result = ["text": .string(answer.text), "response_previewed": .boolean(true)]
            }
            if state == "error" {
                result.merge(Self.failure(account(of: payload, in: session), said: text)) { _, failed in failed }
            } else if state == "aborted" { result["status"] = .string("interrupted") }
            events.append(session.event("message.complete", result))
            session.row = live(session.row)
            session.row["hasActiveRun"] = .boolean(!session.runs.isEmpty)
            events.append(session.event("session.info", [
                "running": .boolean(session.running), "stored_session_id": .string(id), "profile_name": .string(session.profile)
            ]))
            if !session.running {
                let asides = session.asides
                session.asides = []
                for aside in asides { events += try activity("chat", aside) }
            }
            if !session.running, !session.waiting.isEmpty { events += announce(session) }
            if !session.running {
                meter(session)
                // A process change deferred during a turn is independent of its reply.
                // Flush it only after verifying the run, including when replaying held events.
                if session.processesChanged { events += listsChanged(key) }
            }
        }
        return events
    }

    /// Hermes' two for a new chat leave the one they are typed in as it is. The Gateway's start the same chat over:
    /// its messages leave it for good, as far as the app can show them.
    static let emptiesChat = ["/new", "/reset"]

    private static func isCommand(_ text: String) -> Bool {
        text.drop(while: \.isWhitespace).first.map { "/!".contains($0) } ?? false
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
        if method != "session.interrupt", !canSend { throw DirectHermesError.rpcRejected(code: 4030) }
        // Stop waits its turn too: a send still on its way is then the reply it stops.
        try await admit(session.id)
        defer { release(session.id) }
        if method == "session.interrupt" { return try await stop(session, target: target) }
        var text = params["text"]?.string ?? ""
        if method == "slash.exec" { text = params["command"]?.string ?? "" }
        if method == "command.dispatch", let name = params["name"]?.string {
            text = "/" + name + (params["arg"]?.string.map { " " + $0 } ?? "")
        }
        if method == "slash.exec" || method == "command.dispatch", let task = Self.argument(of: "/plan", in: text) {
            // Hermes' own answer to /plan: the prompt to send as the person's message. Nothing has run.
            return .object(["type": .string("send"), "message": .string(Self.planPrompt(task))])
        }
        for command in Self.emptiesChat where Self.argument(of: command, in: text.lowercased()) != nil {
            throw DirectHermesError.rpcRejected(code: 4030, message: HermesRefusalMessage(
                "\(command) empties this chat on OpenClaw, and nothing here brings it back. Start another one with New chat",
                openClaw: true))
        }
        // Hermes calls it /compress. The Gateway's command is /compact, with the same words after it.
        if let focus = Self.argument(of: "/compress", in: text) { text = focus.isEmpty ? "/compact" : "/compact " + focus }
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
        // A command (`/status`) is run by the Gateway itself, with or without the chat's folder.
        do { try await bringBackWorktree(of: session) } catch { guard Self.isCommand(text) else { throw error } }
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
        let busy = session.running || !session.waiting.isEmpty
        // requireIdle requires an anchored leaf and forbids queueMode. Explicit
        // followup also protects an idle send against a concurrent interrupt.
        request["queueMode"] = .string(method == "session.redirect" ? "interrupt" : "followup")
        // A command is run by the Gateway at once. It is no message waiting for the bot.
        let receipt = try await send(request, waitingIn: busy && !side && !Self.isCommand(text) ? session : nil)
        // The Gateway answers "/stop" as it answers Stop: with what it stopped, and no run of the command's own.
        if !side, receipt.object?["runId"] == nil, let stopped = receipt.object?["aborted"]?.boolean {
            if method == "prompt.submit" { return .object(["status": .string("queued")]) }
            return .object(["output": .string(stopped ? "Stopped." : "Nothing was running.")])
        }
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
        // A plan's chat is named after its task, not after the prompt sent for it.
        if method == "prompt.submit", !Self.isCommand(text) { name(session, after: Self.planTask(text) ?? text) }
        if method == "session.redirect" { return .object(["status": .string("redirected"), "text": .string(text)]) }
        return .object(["status": .string(busy ? "queued" : "streaming")])
    }

    /// A message the Gateway listed short of its whole text: one over the page's own limit is cut, and one
    /// too big for a history page (about 128 KB) is only named ("[chat.history omitted: message too large]").
    /// The Gateway gives either whole when asked for it. What it cannot give stays as it was listed.
    private func whole(_ listed: Object, id: JSON?, in session: OpenClawSession) async -> Object {
        guard methods.contains("chat.message.get"), let id = id?.string, !id.isEmpty else { return listed }
        let reply = try? await call("chat.message.get", ["sessionKey": .string(session.key), "sessionId": .string(session.id),
            "messageId": .string(id), "maxChars": .integer(1_000_000)]).object
        guard reply?["ok"] == .boolean(true), let message = reply?["message"]?.object, message["role"] == listed["role"],
              message["__openclaw"]?.object?["id"] == .string(id) else { return listed }
        return message
    }

    func history(_ session: OpenClawSession, latest: Int? = nil, includeEntryIDs: Bool = false) async throws -> [JSON] {
        // The Gateway cuts each text it lists at 8,000 characters unless the request says how many it takes.
        // A tool's output stays the preview it was: the steps under an answer show no more.
        var request: Object = ["sessionKey": .string(session.key), "limit": .integer(200),
                               "maxChars": .integer(500_000), "toolResultMaxChars": .integer(8_000)]
        var pages: [[JSON]] = []
        var ids = Set<Int>()
        var bytes = 0
        var fetched = 0
        var called: [String: (name: String, isDispatched: Bool)] = [:]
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
                guard var message = value.object, let role = message["role"]?.string,
                      let meta = message["__openclaw"]?.object, let seq = meta["seq"]?.integer,
                      seq > 0, ids.insert(seq).inserted, message["truncated"]?.boolean != true else {
                    throw DirectHermesError.invalidResponse
                }
                if meta["truncated"] == .boolean(true), ["user", "assistant"].contains(role), fetched < 32 {
                    fetched += 1
                    message = await whole(message, id: meta["id"], in: session)
                    bytes += Self.text(message["content"]).utf8.count
                    guard bytes <= 32 * 1_048_576 else { throw DirectHermesError.messageTooLarge }
                }
                // The Gateway saves a failed reply's account as a row of its own kind. Live, it is the
                // turn's reply, as on Hermes; read again, it stays one.
                let account = role == "custom" && message["customType"] == .string("run-failed-before-reply")
                    && message["display"] == .boolean(true) && !includeEntryIDs
                var row: Object = ["id": .integer(seq), "role": .string(role == "toolResult" ? "tool" : account ? "assistant" : role),
                    "session_id": .string(session.id), "content": .string(Self.text(message["content"]))]
                if role == "assistant", !includeEntryIDs {
                    row["content"] = .string(artifactText(Self.text(message["content"]), message: message,
                                                          session: session, sequence: seq))
                }
                if role == "user", !includeEntryIDs { row["content"] = .string(Self.shown(Self.text(message["content"]))) }
                if let timestamp = message["timestamp"]?.number { row["timestamp"] = .number(timestamp / 1000) }
                if includeEntryIDs { row["entry_id"] = meta["id"] }
                if let entry = meta["id"]?.string { session.recordEntry(seq, entry, role) }
                // A tool that another tool's program ran (Code Mode) is saved as one row, its call and its result.
                let result = role == "toolResult" ? message : message["customType"] == .string("openclaw.nested-tool.v1")
                    ? message["content"]?.array?.compactMap(\.object).first { $0["type"] == .string("toolResult") } : nil
                if let result {
                    row["role"] = .string("tool")
                    row["content"] = .string(Self.text(result["content"]))
                    row["tool_call_id"] = result["toolCallId"]
                    row["tool_name"] = result["toolName"]
                    row["details"] = result["details"]
                    row["failed"] = result["isError"]
                }
                let calls = (message["content"]?.array ?? []).compactMap { part -> JSON? in
                    guard let block = part.object, block["type"]?.string == "toolCall",
                          var name = block["name"]?.string, let id = block["id"]?.string else { return nil }
                    var arguments = block["arguments"] ?? .object([:])
                    // Tool Search's call for a tool is that tool's step, as it is live.
                    var isDispatched = false
                    if name == "dispatch_action", let inner = arguments.object?["id"]?.string, !inner.isEmpty {
                        name = inner
                        arguments = arguments.object?["args"] ?? .object([:])
                        isDispatched = true
                    }
                    let tool = OpenClawTool(name, arguments)
                    called[id] = (tool.name, isDispatched)
                    let given = tool.arguments ?? .object([:])
                    var call: Object = ["id": .string(id), "function": .object(["name": .string(tool.name),
                        "arguments": addressed(.string(tool.name), given, by: session) ?? given])]
                    call["parent"] = block["parentToolCallId"]
                    return .object(call)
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
        // The tool inside a `dispatch_action` call is saved as a call of its own too, and a result can be on
        // a later page than its call: one step, under the tool's name, as it is live.
        let rows: [JSON] = pages.reversed().flatMap { $0 }.map { value in
            guard var row = value.object else { return value }
            if let calls = row["tool_calls"]?.array {
                let own: [JSON] = calls.compactMap { call in
                    guard var call = call.object else { return nil }
                    if let outer = call.removeValue(forKey: "parent")?.string, called[outer]?.isDispatched == true { return nil }
                    return .object(call)
                }
                row["tool_calls"] = own.isEmpty ? nil : .array(own)
                if own.isEmpty, row["role"] == .string("tool") {
                    // Its result is the outer call's too.
                    for key in ["tool_call_id", "tool_name", "details", "failed"] { row[key] = nil }
                    row["role"] = .string("custom")
                    row["content"] = .string("")
                }
            }
            let details = row.removeValue(forKey: "details")?.object
            let failed = row.removeValue(forKey: "failed")?.boolean == true
            if let tool = row["tool_name"]?.string {
                let name = row["tool_call_id"]?.string.flatMap { called[$0]?.name } ?? OpenClawTool(tool).name
                row["tool_name"] = .string(name)
                if name == "terminal", let text = row["content"]?.string, let result = DirectHermesProjection.jsonText(
                    OpenClawTool.commandResult(text, details: details, failed: failed)) {
                    row["content"] = .string(result)
                }
            }
            return .object(row)
        }
        return await withReactions(rows, of: session)
    }
}
