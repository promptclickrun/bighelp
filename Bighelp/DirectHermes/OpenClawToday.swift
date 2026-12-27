import Foundation

extension OpenClawGateway {
    /// Activity is a read of the current catalog. Never attach these sessions or
    /// grant control over a helper just because it appeared in the dashboard.
    private struct Activity {
        let id: String
        let state: String
        let start: Double
        let end: Double?
        let title: String
        let helper: OpenClawSubagent?
        let scheduled: Object?
        var command: Object?

        var running: Bool { state == "running" }
        var time: Double { running ? start : end ?? start }
        var item: JSON {
            let kind = command != nil ? "command" : helper == nil ? "scheduled" : "subagent"
            var row: Object = ["id": .string(id), "kind": .string(kind),
                "state": .string(state), "startedAt": .number(start / 1000), "title": .string(title)]
            row["endedAt"] = end.map { .number($0 / 1000) }
            return .object(row)
        }
    }

    func today(_ payload: Object, detail: Bool) async throws -> Object {
        let profile = try OpenClawWorkspace.required(payload["agentId"])
        let agent = try await workspace.agentID(profile)
        let id = detail ? try OpenClawWorkspace.required(payload["id"]) : nil
        guard detail || payload["since"]?.number != nil else { throw WorkspaceClientError.invalidRequest }
        let since = (payload["since"]?.number ?? 0) * 1000
        var activities: [Activity] = []
        var truncated = false
        if id == nil || id?.hasPrefix("helper:") == true || id?.hasPrefix("process:") == true {
            let page = try await backgroundActivities(agent: agent, profile: profile, id: id)
            activities = page.items
            truncated = page.truncated
        }
        if id == nil || id?.hasPrefix("cron:") == true,
           methods.isSuperset(of: ["cron.list", "cron.runs"]) {
            activities += try await scheduleActivities(agent: agent, detail: detail)
        }
        if let id {
            guard let activity = activities.first(where: { $0.id == id }) else {
                throw WorkspaceClientError.rejected(code: "activity_not_found")
            }
            var result: Object = ["item": activity.item]
            if let helper = activity.helper {
                result["subagent"] = try await helperDetail(helper, done: activity.state == "done")
            }
            result["command"] = activity.command.map(JSON.object)
            result["scheduled"] = activity.scheduled.map(JSON.object)
            return result
        }
        var seen = Set<String>()
        let items = activities.filter { ($0.running || $0.time >= since) && seen.insert($0.id).inserted }
            .sorted {
                if $0.running != $1.running { return $0.running }
                return $0.time == $1.time ? $0.id < $1.id : $0.time > $1.time
            }
        return ["items": .array(items.prefix(100).map(\.item)), "truncated": .boolean(truncated || items.count > 100)]
    }

    private func backgroundActivities(agent: String, profile: String, id: String?) async throws
        -> (items: [Activity], truncated: Bool) {
        var parents: [String: OpenClawSession] = [:]
        var children: [Object] = []
        var offset = 0
        let prefix = "agent:\(agent):bighelp:"
        repeat {
            let page = try await call("sessions.list", ["offset": .integer(offset), "limit": .integer(200),
                "archived": .string("all"), "excludeCron": .boolean(true)]).object
            let rows = try OpenClawWorkspace.rows(page?["sessions"])
            guard rows.count <= 200 else { throw WorkspaceClientError.invalidResponse }
            for row in rows {
                guard let key = row["key"]?.string, let session = row["sessionId"]?.string, !session.isEmpty else { continue }
                if key.hasPrefix(prefix), row["kind"] == .string("direct"), row["agentId"] == .string(agent),
                   OpenClawSession.isBotChatKey(key) || UUID(uuidString: String(key.dropFirst(prefix.count))) != nil {
                    parents[key] = OpenClawSession(id: session, profile: profile, key: key, row: row)
                } else if row["spawnedBy"]?.string?.hasPrefix(prefix) == true {
                    children.append(row)
                }
            }
            if page?["hasMore"] != .boolean(true) { break }
            guard let next = page?["nextOffset"]?.integer, next > offset, next < 10_000 else {
                throw WorkspaceClientError.capacityExceeded
            }
            offset = next
        } while true
        var activities: [Activity] = children.compactMap { row in
            guard let key = row["spawnedBy"]?.string, let parent = parents[key],
                  let helper = OpenClawSubagent(row, parent: parent),
                  let start = (row["startedAt"] ?? row["createdAt"])?.integer, start > 0 else { return nil }
            let state: String
            switch row["status"]?.string {
            case "running": state = "running"
            case "done": state = "done"
            case "timeout", "failed": state = "failed"
            case "interrupted", "killed": state = "stopped"
            default: state = row["hasActiveRun"] == .boolean(true) ? "running" : "unknown"
            }
            let name = row["label"]?.string ?? row["displayName"]?.string ?? row["derivedTitle"]?.string
            return Activity(id: "helper:\(helper.child.id):\(start)", state: state, start: Double(start),
                end: state == "running" ? nil : row["endedAt"]?.number,
                title: Self.activityText(name ?? "Subagent task"), helper: helper, scheduled: nil)
        }
        guard methods.contains("sessions.processes.list"), id == nil || id?.hasPrefix("process:") == true else {
            return (activities, false)
        }
        // OpenClaw scopes process lookups by key. Bound dashboard fan-out,
        // then rejoin every reply to the exact physical transcript.
        let eligible = parents.values.filter { parent in
            guard parent.id.utf8.count <= 128, !parent.id.contains(":") else { return false }
            return id?.hasPrefix("process:\(parent.id):") ?? true
        }.sorted { ($0.row["updatedAt"]?.number ?? 0) > ($1.row["updatedAt"]?.number ?? 0) }
        var truncated = eligible.count > 12
        for parent in eligible.prefix(12) {
            try Task.checkCancellation()
            let fields: Object = ["key": .string(parent.key), "agentId": .string(agent)]
            guard let page = try? await call("sessions.processes.list", fields).object,
                  page["sessionId"] == .string(parent.id), let processes = page["processes"]?.array,
                  processes.count <= 50 else {
                truncated = true
                continue
            }
            truncated = truncated || page["truncated"] == .boolean(true)
            for value in processes {
                guard let process = value.object, let start = process["startedAt"]?.integer, start > 0,
                      let instance = process["instanceId"]?.string, !instance.isEmpty, instance.utf8.count <= 200,
                      let name = process["name"]?.string, !name.isEmpty else { continue }
                let state = ["running": "running", "completed": "done", "failed": "failed",
                             "killed": "stopped"][process["status"]?.string ?? ""] ?? "unknown"
                let label = Self.activityText(name)
                let key = "process:\(parent.id):\(start):\(instance)"
                var command: Object = ["command": .string(label)]
                if id == key {
                    command["exitCode"] = process["exitCode"]
                    command["output"] = process["tail"]?.string.map { .string(Self.activityText($0)) }
                    command["outputTruncated"] = process["truncated"]
                }
                activities.append(Activity(id: key, state: state, start: Double(start), end: process["endedAt"]?.number,
                    title: label, helper: nil, scheduled: nil, command: command))
            }
        }
        try Task.checkCancellation()
        return (activities, truncated)
    }

    private func helperDetail(_ helper: OpenClawSubagent, done: Bool) async throws -> JSON {
        let messages = try await history(helper.child, latest: 301)
        var steps: [JSON] = []
        var answer: String?
        for message in messages {
            guard let row = message.object, row["role"] == .string("assistant") else { continue }
            if let text = row["content"]?.string, !text.isEmpty {
                let redacted = Self.activityText(text)
                answer = redacted
                var step: Object = ["kind": .string("message"), "preview": .string(String(redacted.prefix(400)))]
                step["at"] = row["timestamp"]
                steps.append(.object(step))
            }
            for call in row["tool_calls"]?.array ?? [] {
                guard let name = call.object?["function"]?.object?["name"]?.string else { continue }
                var step: Object = ["kind": .string("tool"), "tool": .string(Self.activityText(name))]
                step["at"] = row["timestamp"]
                steps.append(.object(step))
            }
        }
        var result: Object = ["steps": .array(Array(steps.suffix(300))),
                              "stepsTruncated": .boolean(steps.count > 300 || messages.count >= 301)]
        result["model"] = helper.child.row["model"]?.string.map { .string(Self.activityText($0)) }
        if done { result["summary"] = answer.map(JSON.string) }
        return .object(result)
    }

    /// Join the run ledger to the selected agent's own jobs. A deleted or
    /// reassigned job cannot be recovered from an unscoped run identifier.
    private func scheduleActivities(agent: String, detail: Bool) async throws -> [Activity] {
        let filter: Object = ["agentId": .string(agent), "limit": .integer(100)]
        var jobs: [String: String] = [:]
        var result: [Activity] = []
        var request = filter
        request["includeDisabled"] = .boolean(true)
        var offset = 0
        repeat {
            request["offset"] = .integer(offset)
            let page = try await call("cron.list", request).object
            for job in try OpenClawWorkspace.rows(page?["jobs"]) {
                guard (job["effectiveAgentId"] ?? job["agentId"]) == .string(agent),
                      let id = job["id"]?.string, !id.isEmpty, id.utf8.count <= 160,
                      let name = job["name"]?.string else { continue }
                let title = Self.activityText(name)
                jobs[id] = title
                guard let start = job["state"]?.object?["runningAtMs"]?.integer, start > 0 else { continue }
                result.append(Activity(id: "cron:\(id):\(start)", state: "running", start: Double(start), end: nil,
                    title: title, helper: nil, scheduled: ["job": .string(title), "status": .string("running")]))
            }
            if page?["hasMore"] != .boolean(true) { break }
            guard let next = page?["nextOffset"]?.integer, next > offset, next < 500 else {
                throw WorkspaceClientError.capacityExceeded
            }
            offset = next
        } while true
        if jobs.isEmpty { return result }
        request = filter
        request["scope"] = .string("all")
        request["sortDir"] = .string("desc")
        request["view"] = .string(detail ? "full" : "summary")
        let page = try await call("cron.runs", request).object
        for entry in try OpenClawWorkspace.rows(page?["entries"]) {
            guard let id = entry["jobId"]?.string, let name = jobs[id],
                  entry["agentId"] == nil || entry["agentId"] == .string(agent),
                  entry["sessionKey"]?.string?.hasPrefix("agent:\(agent):") != false,
                  let start = entry["runAtMs"]?.integer, start > 0, let end = entry["ts"]?.number,
                  let status = entry["status"]?.string else { continue }
            let state = ["ok": "done", "error": "failed", "skipped": "stopped"][status] ?? "unknown"
            var body: Object = ["job": .string(name), "status": .string(status)]
            if detail {
                body["output"] = entry["summary"]?.string.map { .string(Self.activityText($0)) }
                body["error"] = entry["error"]?.string.map { .string(Self.activityText($0)) }
            }
            result.append(Activity(id: "cron:\(id):\(start)", state: state, start: Double(start), end: end,
                                   title: name, helper: nil, scheduled: body))
        }
        return result
    }

    private static func activityText(_ value: String) -> String {
        HermesLogRedactor.redact(String(value.prefix(16_000))).replacingOccurrences(
            of: #"(?:[A-Za-z]:)?[/\\][^\s<>]*"#, with: "[path]", options: .regularExpression)
    }
}
