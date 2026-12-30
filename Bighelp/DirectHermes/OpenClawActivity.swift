import Foundation

extension OpenClawGateway {
    /// The plugin's `agents/activity` answer from what the Gateway lists: each bot's Bot Chat state
    /// and the work it left running. No chat is opened, resumed or read to learn it.
    func botActivity(_ payload: Object) async throws -> Object {
        guard let asked = payload["agentIds"]?.array?.compactMap(\.string), !asked.isEmpty, asked.count <= 64 else {
            throw WorkspaceClientError.invalidRequest
        }
        // One read for every bot: only chats with a run are in it.
        let page = try await call("sessions.list", ["activeOnly": .boolean(true), "limit": .integer(200)]).object
        let active = try OpenClawWorkspace.rows(page?["sessions"]).filter { $0["hasActiveRun"] == .boolean(true) }
        let agents = try await workspace.roster()
        var waiting: Set<String>?
        var result: [JSON] = []
        var seen = Set<String>()
        for profile in asked where seen.insert(profile).inserted {
            // A bot that isn't on this computer is left out: the app shows nothing for it.
            guard let agent = agents.first(where: { $0.profile == profile })?.id else { continue }
            let prefix = "agent:\(agent):"
            let mine = active.filter { $0["agentId"] == .string(agent) && $0["key"]?.string?.hasPrefix(prefix) == true }
            var row: Object = ["agentId": .string(profile), "state": .string("idle")]
            let botChat = mine.first { chat in
                guard let key = chat["key"]?.string, key.hasPrefix(prefix + "bighelp:"), let id = chat["sessionId"]?.string else {
                    return false
                }
                return sessions[id]?.superseded != true && OpenClawSession(id: id, profile: profile, key: key, row: chat).canonical
            }
            if let key = botChat?["key"]?.string {
                // A bot that asks has a run that waits, so the four lists are read only now.
                if waiting == nil { waiting = await waitingChats(active: active) }
                if waiting?.contains(key) == true {
                    row["state"] = .string("waiting")
                } else {
                    row["state"] = .string("working")
                    row["tool"] = working[key].map(JSON.string)
                }
            }
            // Helpers and scheduled runs have runs of their own. Commands are counted on the rows
            // of the chat list, which the app keeps current.
            let runs = mine.filter { run in
                guard let key = run["key"]?.string else { return false }
                return key.hasPrefix(prefix + "cron:") ||
                    (key.hasPrefix(prefix + "subagent:") && run["spawnedBy"]?.string?.hasPrefix(prefix) == true)
            }
            let commands = sessions.values.filter { $0.profile == profile }
                .reduce(0) { $0 + max(0, $1.row["backgroundProcessCount"]?.integer ?? 0) }
            if runs.count + commands > 0 {
                var work: Object = ["count": .integer(runs.count + commands)]
                let newest = runs.max { ($0["startedAt"]?.number ?? 0) < ($1["startedAt"]?.number ?? 0) }
                work["title"] = newest?["label"] ?? newest?["displayName"]
                row["background"] = .object(work)
            }
            result.append(.object(row))
        }
        return ["agents": .array(result)]
    }

    /// The chats where an approval or a question this device may answer waits, by key.
    private func waitingChats(active: [Object]) async -> Set<String> {
        var keys = Set<String>()
        for list in ["exec.approval.list", "plugin.approval.list", "openclaw.approval.list", "question.list"] {
            guard let reply = try? await promptLists(list, [:]) else { continue }
            for row in (list == "question.list" ? reply.object?["questions"]?.array : reply.array) ?? [] {
                let source = list == "question.list" ? row.object : row.object?["request"]?.object
                guard let key = source?["sessionKey"]?.string,
                      row.object?["status"] == nil || row.object?["status"] == .string("pending") else { continue }
                if list == "openclaw.approval.list" {
                    // System-agent inventory names the private delegation session. Only the
                    // exact originating chat and active run can be shown as needing its owner.
                    guard let run = source?["runId"]?.string,
                          let expires = row.object?["expiresAtMs"]?.integer,
                          expires > Int(Date.now.timeIntervalSince1970 * 1_000),
                          row.object?["canDecide"] != .boolean(false),
                          active.contains(where: { $0["key"] == .string(key) && $0["activeRunIds"]?.array?.contains(.string(run)) == true }) else { continue }
                }
                keys.insert(key)
            }
        }
        return keys
    }

    /// The Gateway sends every chat's frames to every device. Two things are read from them here:
    /// the tool a run is in, for `botActivity`, and that a run ended, which Hermes says with
    /// `sessions.changed`. OpenClaw says a list changed only to a subscription that also carries
    /// every chat's rows and messages, about ten times the traffic of the chats themselves.
    func noteWork(_ name: String, _ payload: Object) -> [Wire] {
        guard let key = payload["sessionKey"]?.string, key.utf8.count <= 512,
              !key.contains(":subagent:"), !key.contains(":bighelp-side:") else { return [] }
        if name == "agent" {
            guard let data = payload["data"]?.object else { return [] }
            if payload["stream"] == .string("item"), data["kind"] == .string("tool") {
                if data["phase"] == .string("start"), working.count < 256 || working[key] != nil {
                    working[key] = data["name"]?.string.map { OpenClawTool($0).name }
                } else if data["phase"] == .string("end") {
                    working[key] = nil
                }
            }
            // A chat the app has never listed exists from its first run.
            return payload["stream"] == .string("lifecycle") && data["phase"] == .string("start") && keyIndex[key] == nil
                ? [Self.changed("sessions.changed")] : []
        }
        guard ["final", "error", "aborted"].contains(payload["state"]?.string ?? "") else { return [] }
        working[key] = nil
        // An attached chat already publishes its own completion and title.
        if let id = keyIndex[key], sessions[id]?.attached == true { return [] }
        return [Self.changed("sessions.changed")]
    }

    /// A notice makes the app read the chat list again. A chat that is open here and still works
    /// says nothing yet: the end of that work will, and a row read in the middle of a run can land
    /// after the run ended and say it still runs.
    func listsChanged(_ key: String) -> [Wire] {
        if let id = keyIndex[key], let session = sessions[id], session.attached {
            session.processesChanged = session.running
            if session.running { return [] }
        }
        return [Self.changed("sessions.changed")]
    }

    /// Hermes' notice that a list changed: for no chat, with nothing in it.
    static func changed(_ type: String) -> Wire {
        .event(.init(type: type, sessionID: "", payload: [:], sequence: nil))
    }
}
