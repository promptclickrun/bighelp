import Foundation

/// A child stays outside the regular catalog. Its parent must still be
/// attached, and reads and controls must name the same physical child.
@MainActor
struct OpenClawSubagent {
    let parent: OpenClawSession
    let child: OpenClawSession
    let run: String?
    var id: String { child.id + (run.map { ":" + $0 } ?? "") }

    init?(_ row: OpenClawGateway.Object, parent: OpenClawSession) {
        guard let key = row["key"]?.string, key.utf8.count <= 512,
              let agent = row["agentId"]?.string, !agent.isEmpty, !agent.contains(":"),
              key.hasPrefix("agent:\(agent):subagent:"),
              row["spawnedBy"]?.string == parent.key, row["parentSessionId"]?.string == parent.id,
              row["parentSessionKey"] == nil || row["parentSessionKey"]?.string == parent.key,
              row["controlOwnerSessionKey"] == nil || row["controlOwnerSessionKey"]?.string == parent.key,
              let id = row["sessionId"]?.string, id != parent.id, !id.isEmpty, id.utf8.count <= 255,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [45, 95].contains($0) }) else { return nil }
        self.parent = parent
        child = OpenClawSession(id: id, profile: parent.profile, key: key, row: row)
        if row["hasActiveRun"]?.boolean == true, let runs = row["activeRunIds"]?.array, runs.count == 1,
           let active = runs.first?.string, !active.isEmpty, active.utf8.count <= 255 {
            run = active
        } else {
            run = nil
        }
    }
}

extension OpenClawGateway {
    private func roster(_ parent: OpenClawSession) async throws -> JSON {
        var rows: [JSON] = []
        var children: [String: OpenClawSubagent] = [:]
        let steer = canSend && methods.isSuperset(of: ["sessions.steerTarget", "sessions.steerActive"])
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
                guard let row = value.object, let helper = OpenClawSubagent(row, parent: parent),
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
                    "accepting_steer": .boolean(steer && helper.run != nil && row["sendDisabledReason"]?.string == nil)]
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
        guard let row = response.object?["session"]?.object, let helper = OpenClawSubagent(row, parent: prior.parent),
              helper.child.key == prior.child.key, helper.child.id == prior.child.id,
              sessions[prior.parent.id] === prior.parent, prior.parent.attached,
              helpers[prior.child.id]?.child === prior.child else { throw DirectHermesError.identityChanged }
        return helper
    }

    func subagent(_ parent: OpenClawSession, _ method: String, _ params: Object) async throws -> JSON {
        guard parent.attached, sessions[parent.id] === parent else { throw DirectHermesError.identityChanged }
        if method == "subagent.list" { return try await roster(parent) }
        guard let id = params["subagent_id"]?.string,
              let prior = helpers.values.first(where: { $0.parent === parent && $0.id == id }) else {
            throw DirectHermesError.rpcRejected(code: 4001)
        }
        if method == "subagent.tail" {
            return try await subagentPage(prior.child.id, profile: parent.profile, limit: 100, offset: 0)
        }
        let current = try await currentHelper(prior)
        guard canSend, let run = prior.run, current.run == run else { throw DirectHermesError.identityChanged }
        var target: Object = ["sessionKey": .string(current.child.key), "sessionId": .string(current.child.id),
                              "runId": .string(run)]
        if method == "subagent.interrupt", methods.contains("chat.abort") {
            let result = try await call("chat.abort", target)
            guard let aborted = result.object?["aborted"]?.boolean else { throw DirectHermesError.invalidResponse }
            return .object(["found": .boolean(aborted)])
        }
        guard method == "subagent.steer", methods.isSuperset(of: ["sessions.steerTarget", "sessions.steerActive"]),
              current.child.row["sendDisabledReason"]?.string == nil,
              let text = params["text"]?.string, !text.isEmpty, text.utf8.count <= 65_536 else {
            throw DirectHermesError.rpcRejected(code: 4002)
        }
        let reply = try await call("sessions.steerTarget", ["sessionKey": .string(current.child.key)])
        guard let selected = reply.object?["target"]?.object, selected["sessionId"] == target["sessionId"],
              selected["runId"] == target["runId"], sessions[parent.id] === parent, parent.attached,
              helpers[prior.child.id]?.child === prior.child else { return .object(["status": .string("rejected")]) }
        target["message"] = .string(text)
        target["idempotencyKey"] = .string(UUID().uuidString)
        let result = try await call("sessions.steerActive", target)
        switch result.object?["status"]?.string {
        case "accepted": return .object(["status": .string("queued")])
        case "rejected": return .object(["status": .string("rejected")])
        default: throw DirectHermesError.disconnected(outcomeUnknown: true)
        }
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
    /// Mirror a known child only while the same physical parent is attached.
    /// Helper replies, tool arguments and progress never enter the main chat.
    func helperActivity(_ name: String, _ payload: Object, key: String, run: String) -> [Wire] {
        guard let helper = helpers.values.first(where: { $0.child.key == key && $0.run == run }),
              let origin = helpers[helper.child.id], origin.child === helper.child,
              payload["sessionId"] == nil || payload["sessionId"] == .string(helper.child.id),
              sessions[helper.parent.id] === helper.parent, helper.parent.attached else { return [] }
        let child = helper.child
        guard child.lastCompletedRun != run else { return [] }
        var fields: Object = ["child_session_id": .string(child.id), "subagent_id": .string(helper.id),
                              "status": .string("running")]
        fields["goal"] = child.row["label"] ?? child.row["displayName"] ?? child.row["derivedTitle"]
        fields["model"] = child.row["model"]
        let send = { (type: String, body: Object) in [helper.parent.event(type, body)] }
        if name == "agent" {
            guard let data = payload["data"]?.object else { return [] }
            if payload["stream"] == .string("lifecycle"), data["phase"] == .string("start") {
                return send("subagent.start", fields)
            }
            guard payload["stream"] == .string("tool"), data["phase"] == .string("start"),
                  let tool = data["name"]?.string, !tool.isEmpty, tool.utf8.count <= 128 else { return [] }
            fields["tool_name"] = .string(tool)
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
