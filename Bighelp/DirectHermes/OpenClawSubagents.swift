import Foundation

/// A child stays outside the regular catalog. Its parent must still be
/// attached, and reads and controls must name the same physical child.
@MainActor
struct OpenClawSubagent {
    let parent: OpenClawSession
    let child: OpenClawSession
    let run: String?
    var id: String { child.id + (run.map { ":" + $0 } ?? "") }

    /// A helper's row names the chat that spawned it by key (`spawnedBy`). The Gateway sends the
    /// chat's physical ID only for a fork, and run IDs only on some lists: what a row does name
    /// must match, and `seen` is the run already known for this child from its own events.
    init?(_ row: OpenClawGateway.Object, parent: OpenClawSession, run seen: String? = nil) {
        guard let key = row["key"]?.string, key.utf8.count <= 512,
              let agent = row["agentId"]?.string, !agent.isEmpty, !agent.contains(":"),
              key.hasPrefix("agent:\(agent):subagent:"),
              row["spawnedBy"]?.string == parent.key,
              (row["parentSessionId"] ?? .null) == .null || row["parentSessionId"]?.string == parent.id,
              row["parentSessionKey"] == nil || row["parentSessionKey"]?.string == parent.key,
              row["controlOwnerSessionKey"] == nil || row["controlOwnerSessionKey"]?.string == parent.key,
              let id = row["sessionId"]?.string, id != parent.id, !id.isEmpty, id.utf8.count <= 255,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [45, 95].contains($0) }) else { return nil }
        self.parent = parent
        child = OpenClawSession(id: id, profile: parent.profile, key: key, row: row)
        let active: String?
        if let listed = row["activeRunIds"]?.array {
            active = listed.count == 1 ? listed.first?.string : nil
        } else {
            active = seen
        }
        if row["hasActiveRun"]?.boolean == true, let active, !active.isEmpty, active.utf8.count <= 255 {
            run = active
        } else {
            run = nil
        }
    }
}

extension OpenClawGateway {
    /// The run a listed helper is on. A run seen on its own events stands, else the child's history
    /// names the one in flight.
    private func activeRun(_ row: Object, parent: OpenClawSession) async -> String? {
        guard row["hasActiveRun"]?.boolean == true, row["activeRunIds"] == nil,
              let id = row["sessionId"]?.string, let key = row["key"]?.string else { return nil }
        if let old = helpers[id], old.parent === parent, old.child.key == key, let run = old.run,
           old.child.lastCompletedRun != run { return run }
        let page = try? await call("chat.history", ["sessionKey": .string(key), "limit": .integer(1)]).object
        guard page?["sessionId"]?.string == id else { return nil }
        return page?["inFlightRun"]?.object?["runId"]?.string
    }

    private func roster(_ parent: OpenClawSession) async throws -> JSON {
        var rows: [JSON] = []
        var children: [String: OpenClawSubagent] = [:]
        let before = Set(helpers.keys)
        var offset = 0
        while rows.count < 256 {
            let response = try await call("sessions.list", [
                "spawnedBy": .string(parent.key), "subagentView": .string("working"),
                "limit": .integer(100), "offset": .integer(offset)
            ]).object
            guard let page = response?["sessions"]?.array, page.count <= 100 else {
                throw DirectHermesError.invalidResponse
            }
            for value in page where rows.count < 256 {
                guard let row = value.object,
                      let helper = OpenClawSubagent(row, parent: parent, run: await activeRun(row, parent: parent)),
                      children[helper.child.id] == nil, sessions[helper.child.id] == nil else { continue }
                if let old = helpers[helper.child.id], old.parent === parent, old.child.key == helper.child.key,
                   old.run == helper.run {
                    // Preserve accumulated stream offsets across roster refreshes.
                    old.child.row = row
                    children[helper.child.id] = old
                } else {
                    children[helper.child.id] = helper
                }
                var item: Object = ["subagent_id": .string(helper.id), "child_session_id": .string(helper.child.id),
                    "goal": row["label"] ?? row["displayName"] ?? row["derivedTitle"] ?? .string("Subagent task"),
                    "status": row["status"] ?? .string("running"),
                    "accepting_steer": .boolean(canSend && helper.run != nil && row["sendDisabledReason"]?.string == nil)]
                item["model"] = row["model"]
                item["started_at"] = (row["startedAt"] ?? row["createdAt"])?.number.map { .number($0 / 1_000) }
                rows.append(.object(item))
            }
            guard response?["hasMore"]?.boolean == true else { break }
            guard let next = response?["nextOffset"]?.integer, next > offset, next < 10_000 else {
                throw DirectHermesError.invalidResponse
            }
            offset = next
        }
        guard sessions[parent.id] === parent, parent.attached else { throw DirectHermesError.identityChanged }
        // A helper that started while the list was read is not in it. Its own events brought it in.
        for (id, helper) in helpers where !before.contains(id) && helper.parent === parent && children[id] == nil {
            children[id] = helper
        }
        let retained = helpers.filter { sessions[$0.value.parent.id] === $0.value.parent &&
            $0.value.parent.attached && $0.value.parent !== parent }
        guard retained.count + children.count <= 1_024, retained.keys.allSatisfy({ children[$0] == nil }) else {
            throw DirectHermesError.invalidResponse
        }
        helpers = retained.merging(children) { _, latest in latest }
        return .object(["subagents": .array(rows)])
    }

    private func currentHelper(_ prior: OpenClawSubagent) async throws -> OpenClawSubagent {
        let response = try await call("sessions.describe", ["key": .string(prior.child.key)])
        guard let row = response.object?["session"]?.object,
              let helper = OpenClawSubagent(row, parent: prior.parent, run: prior.run),
              helper.child.key == prior.child.key, helper.child.id == prior.child.id,
              sessions[prior.parent.id] === prior.parent, prior.parent.attached,
              helpers[prior.child.id]?.child === prior.child else { throw DirectHermesError.identityChanged }
        return helper
    }

    func subagent(_ parent: OpenClawSession, _ method: String, _ params: Object) async throws -> JSON {
        guard parent.attached, sessions[parent.id] === parent else { throw DirectHermesError.identityChanged }
        if method == "subagent.list" { return try await roster(parent) }
        guard let id = params["subagent_id"]?.string else { throw DirectHermesError.rpcRejected(code: 4001) }
        if method == "subagent.tail" {
            // Saved steps belong to the child, whichever run the ID was made for, and they
            // still open once the helper ended and the list no longer has it.
            let child = String(id.prefix { $0 != ":" })
            if helpers[child] == nil { _ = await endedHelper(child, profile: parent.profile) }
            guard helpers[child]?.parent === parent else { throw DirectHermesError.rpcRejected(code: 4001) }
            return try await subagentPage(child, profile: parent.profile, limit: 100, offset: 0)
        }
        guard let prior = helpers.values.first(where: { $0.parent === parent && $0.id == id }) else {
            throw DirectHermesError.rpcRejected(code: 4001)
        }
        let current = try await currentHelper(prior)
        let rejected: JSON = .object(["status": .string("rejected")])
        guard canSend, let run = prior.run else { throw DirectHermesError.identityChanged }
        guard current.run == run else {
            // On another run now, the control would reach work this row never showed.
            // Ended, there is nothing left to reach.
            guard current.run == nil else { throw DirectHermesError.identityChanged }
            return method == "subagent.interrupt" ? .object(["found": .boolean(false)]) : rejected
        }
        var target: Object = ["sessionKey": .string(current.child.key), "sessionId": .string(current.child.id),
                              "runId": .string(run)]
        if method == "subagent.interrupt", methods.contains("chat.abort") {
            let result = try await call("chat.abort", target)
            guard let aborted = result.object?["aborted"]?.boolean else { throw DirectHermesError.invalidResponse }
            return .object(["found": .boolean(aborted)])
        }
        guard method == "subagent.steer", current.child.row["sendDisabledReason"]?.string == nil,
              let text = params["text"]?.string, !text.isEmpty, text.utf8.count <= 65_536 else {
            throw DirectHermesError.rpcRejected(code: 4002)
        }
        var strict = methods.isSuperset(of: ["sessions.steerTarget", "sessions.steerActive"])
        if strict {
            do {
                let reply = try await call("sessions.steerTarget", ["sessionKey": .string(current.child.key)])
                guard let selected = reply.object?["target"]?.object, selected["sessionId"] == target["sessionId"],
                      selected["runId"] == target["runId"] else { return rejected }
            } catch DirectHermesError.rpcRejected(code: 4030, _) {
                // The Gateway keeps active-only steering for an identified person. Nothing was sent yet.
                strict = false
            }
        }
        guard sessions[parent.id] === parent, parent.attached,
              helpers[prior.child.id]?.child === prior.child else { return rejected }
        target["message"] = .string(text)
        target["idempotencyKey"] = .string(UUID().uuidString)
        if !strict {
            // As for the chat itself: chat.send reads commands, so none goes this way.
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.hasPrefix("!") else { return rejected }
            target["runId"] = nil
            target["expectedSessionId"] = .string(current.child.id)
            target["queueMode"] = .string("steer")
            let receipt = try await call("chat.send", target)
            guard receipt.object?["runId"]?.string?.isEmpty == false,
                  ["started", "in_flight", "ok"].contains(receipt.object?["status"]?.string ?? "") else {
                throw DirectHermesError.disconnected(outcomeUnknown: true)
            }
            return .object(["status": .string("queued")])
        }
        let result = try await call("sessions.steerActive", target)
        switch result.object?["status"]?.string {
        case "accepted": return .object(["status": .string("queued")])
        case "rejected": return .object(["status": .string("rejected")])
        default: throw DirectHermesError.disconnected(outcomeUnknown: true)
        }
    }

    /// A helper that ended is in no working list, and a new connection has seen none of its
    /// frames. Its saved steps still open: it is found among the helpers of this bot's open chats.
    func endedHelper(_ id: String, profile: String) async -> Bool {
        guard helpers[id] == nil, sessions[id] == nil, helpers.count < 1_024, !id.isEmpty, id.utf8.count <= 255 else {
            return helpers[id] != nil
        }
        for parent in sessions.values.filter({ $0.attached && $0.profile == profile }).prefix(8) {
            guard let page = try? await call("sessions.list", ["spawnedBy": .string(parent.key), "limit": .integer(100)]),
                  let row = page.object?["sessions"]?.array?.compactMap(\.object).first(where: { $0["sessionId"]?.string == id }),
                  let helper = OpenClawSubagent(row, parent: parent),
                  sessions[parent.id] === parent, parent.attached, sessions[id] == nil else { continue }
            helpers[id] = helpers[id] ?? helper
            return true
        }
        return false
    }

    func subagentPage(_ id: String, profile: String, limit: Int, offset: Int) async throws -> JSON {
        guard let prior = helpers[id], prior.parent.profile == profile,
              (1...500).contains(limit), (0...50_000).contains(offset) else {
            throw DirectHermesError.rpcRejected(code: 4001)
        }
        let current = try await currentHelper(prior)
        let messages = try await history(current.child, latest: limit + offset)
        guard sessions[prior.parent.id] === prior.parent, prior.parent.attached,
              helpers[id]?.child === prior.child else { throw DirectHermesError.identityChanged }
        let slice = Array(messages.dropLast(min(messages.count, offset)).suffix(limit))
        return .object(["session_id": .string(id), "profile": .string(profile), "messages": .array(slice),
                        "pagination": .object(["limit": .integer(limit), "order": .string("latest"),
                            "offset": .integer(offset), "returned": .integer(slice.count)])])
    }
}

extension OpenClawGateway {
    private func helperFields(_ helper: OpenClawSubagent) -> Object {
        let row = helper.child.row
        var fields: Object = ["child_session_id": .string(helper.child.id), "subagent_id": .string(helper.id),
                              "status": .string("running")]
        fields["goal"] = row["label"] ?? row["displayName"] ?? row["derivedTitle"]
        fields["model"] = row["model"]
        fields["started_at"] = (row["startedAt"] ?? row["createdAt"])?.number.map { .number($0 / 1_000) }
        return fields
    }

    /// A helper the bot starts while its chat is open is in no list the app has read. Its first
    /// frame names the chat that spawned it, its own session and its run.
    private func startedHelper(_ name: String, _ payload: Object, key: String, run: String) -> OpenClawSubagent? {
        guard name == "agent", payload["stream"] == .string("lifecycle"), let data = payload["data"]?.object,
              data["phase"] == .string("start"), let owner = payload["spawnedBy"]?.string,
              let id = keyIndex[owner], let parent = sessions[id], parent.attached else { return nil }
        var row: Object = ["key": .string(key), "spawnedBy": .string(owner), "hasActiveRun": .boolean(true)]
        row["agentId"] = payload["agentId"]
        row["sessionId"] = payload["sessionId"]
        row["startedAt"] = data["startedAt"]
        guard let helper = OpenClawSubagent(row, parent: parent, run: run),
              sessions[helper.child.id] == nil else { return nil }
        if helpers.count >= 1_024 { helpers = helpers.filter { $0.value.child.lastCompletedRun == nil } }
        guard helpers.count < 1_024 else { return nil }
        helpers[helper.child.id] = helper
        guard methods.contains("sessions.describe") else { return helper }
        Task { @MainActor [weak self] in
            // The frame has no name for the helper. Its row does: say the start again with it.
            guard let self, let row = try? await call("sessions.describe", ["key": .string(key)]).object?["session"]?.object,
                  OpenClawSubagent(row, parent: parent, run: run)?.child.id == helper.child.id,
                  helpers[helper.child.id]?.child === helper.child else { return }
            helper.child.row = row
            guard helper.child.lastCompletedRun != run, sessions[parent.id] === parent, parent.attached else { return }
            publish?([parent.event("subagent.start", helperFields(helper))])
        }
        return helper
    }

    /// Mirror a child only while the same physical parent is attached.
    /// Helper replies, tool arguments and progress never enter the main chat.
    func helperActivity(_ name: String, _ payload: Object, key: String, run: String) -> [Wire] {
        guard let helper = helpers.values.first(where: { $0.child.key == key && $0.run == run })
                ?? startedHelper(name, payload, key: key, run: run),
              let origin = helpers[helper.child.id], origin.child === helper.child,
              payload["sessionId"] == nil || payload["sessionId"] == .string(helper.child.id),
              sessions[helper.parent.id] === helper.parent, helper.parent.attached else { return [] }
        let child = helper.child
        guard child.lastCompletedRun != run else { return [] }
        var fields = helperFields(helper)
        let send = { (type: String, body: Object) in [helper.parent.event(type, body)] }
        if name == "agent" {
            guard let data = payload["data"]?.object else { return [] }
            if payload["stream"] == .string("lifecycle"), data["phase"] == .string("start") {
                return send("subagent.start", fields)
            }
            // A step comes on `item`, and to the device that sent the turn on `tool` as well.
            let step = payload["stream"]?.string
            guard step == "tool" || (step == "item" && data["kind"] == .string("tool")),
                  data["phase"] == .string("start"), let tool = data["name"]?.string, !tool.isEmpty,
                  tool.utf8.count <= 128, child.tools.count < 4_096,
                  child.tools.insert(data["toolCallId"]?.string ?? "#\(child.tools.count)").inserted else { return [] }
            fields["tool_name"] = .string(OpenClawTool(tool).name)
            fields["tool_count"] = .integer(child.tools.count)
            return send("subagent.tool", fields)
        }
        guard name == "chat", let state = payload["state"]?.string else { return [] }
        let previous = child.partial[run] ?? ""
        let snapshot = payload["message"]?.object?["content"].map { Self.text($0) }
        if state == "delta" {
            let delta = payload["deltaText"]?.string ?? ""
            let text = snapshot ?? (payload["replace"] == .boolean(true) ? delta : previous + delta)
            guard text.utf8.count <= 65_536, text.hasPrefix(previous), text != previous else { return [] }
            child.partial[run] = text
            fields["text"] = .string(String(text.dropFirst(previous.count)))
            return send("subagent.text", fields)
        }
        guard let status = ["final": "completed", "error": "failed", "aborted": "interrupted"][state] else { return [] }
        child.lastCompletedRun = run
        child.partial[run] = nil
        fields["status"] = .string(status)
        if state == "final" { fields["summary"] = .string(String((snapshot ?? previous).prefix(4000))) }
        return send("subagent.complete", fields)
    }
}

extension OpenClawGateway {
    /// The open chat's background commands, as Hermes' `process.list` and `process.kill`.
    func commands(_ session: OpenClawSession, _ method: String, _ params: Object,
                  now: Date = .now) async throws -> JSON {
        guard methods.contains("sessions.processes.list") else { throw DirectHermesError.rpcRejected(code: -32601) }
        let agent = try await workspace.agentID(session.profile)
        var scope: Object = ["key": .string(session.key), "agentId": .string(agent)]
        let page = try await call("sessions.processes.list", scope).object
        // The key can point at a newer chat than the one that is open.
        guard page?["sessionId"]?.string == session.id, let listed = page?["processes"]?.array, listed.count <= 50,
              sessions[session.id] === session, session.attached else { throw DirectHermesError.rpcRejected(code: 4001) }
        let rows = listed.compactMap(\.object)
        if method == "process.list" {
            let now = now.timeIntervalSince1970 * 1_000
            return .object(["processes": .array(rows.compactMap { process -> JSON? in
                guard let id = process["processId"]?.string, let name = process["name"]?.string else { return nil }
                let state = process["status"]?.string
                var row: Object = ["session_id": .string(id), "command": .string(name),
                                   "status": .string(state == "running" ? "running" : "exited")]
                // Hermes gives how long ago it started, which the chat turns back into a time.
                row["uptime_seconds"] = process["startedAt"]?.number.map { .number(max(0, (now - $0) / 1_000)) }
                row["exit_code"] = process["exitCode"]
                if state != "running" { row["completion_reason"] = .string(state == "killed" ? "killed" : "exited") }
                row["output_tail"] = process["tail"]
                return .object(row)
            })])
        }
        guard let id = params["process_id"]?.string,
              let process = rows.first(where: { $0["processId"]?.string == id }) else {
            return .object(["status": .string("not_found")])
        }
        guard process["status"]?.string == "running" else { return .object(["status": .string("already_exited")]) }
        guard canSend, methods.contains("sessions.processes.stop"), process["canStop"]?.boolean != false,
              let instance = process["instanceId"]?.string else { throw DirectHermesError.rpcRejected(code: 4030) }
        scope["sessionId"] = .string(session.id)
        scope["processId"] = .string(id)
        scope["instanceId"] = .string(instance)
        guard let requested = try await call("sessions.processes.stop", scope).object?["requested"]?.boolean else {
            throw DirectHermesError.invalidResponse
        }
        // Not requested: it ended, or was replaced, between the list and the stop.
        return .object(["status": .string(requested ? "killed" : "already_exited")])
    }
}
