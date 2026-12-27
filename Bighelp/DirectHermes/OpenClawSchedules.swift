import Foundation

// MARK: - OpenClaw schedules

extension OpenClawWorkspace {
    func schedules(_ request: DirectHermesHTTPRequest, path: [String], profile: String,
                   query: [String: String]) async throws -> JSON? {
        if request.path == "/api/cron/delivery-targets", request.method == .get {
            return .object(["targets": .array([.object(["id": .string("local"),
                "name": .string("Save the result"), "home_target_set": .boolean(true)])])])
        }
        guard path.starts(with: ["api", "cron", "jobs"]), path.count <= 5 else { return nil }
        let row = try await agent(profile)
        if path.count == 3 {
            switch request.method {
            case .get: return try await scheduleList(row)
            case .post:
                guard let body = request.body else { throw WorkspaceClientError.invalidRequest }
                var params = try Self.schedulePatch(body, previous: nil)
                params["agentId"] = .string(row.id)
                params["sessionTarget"] = .string("isolated")
                params["wakeMode"] = .string("now")
                let added = try await call("cron.add", params)
                guard let job = added.object, Self.belongs(job, to: row) else { throw WorkspaceClientError.outcomeUnknown }
                return try Self.task(job, profile: row.profile, requested: body["schedule"]?.string)
            default: return nil
            }
        }
        guard let id = path[3].removingPercentEncoding, !id.isEmpty, id.utf8.count <= 160,
              !id.contains("/"), !id.contains("\\") else { throw WorkspaceClientError.invalidRequest }
        let key: Object = ["id": .string(id)]
        // A cron ID alone does not bind an operation to the selected agent.
        let job = try await call("cron.get", key).object
        guard let job, job["id"]?.string == id, Self.belongs(job, to: row) else {
            throw WorkspaceClientError.rejected(code: "not_found")
        }
        if request.method == .get {
            if path.count == 4 { return try Self.task(job, profile: profile) }
            guard path[4] == "runs", let limit = Int(query["limit"] ?? "20"), (1...100).contains(limit)
            else { throw WorkspaceClientError.invalidRequest }
            return try await runs(row, id: id, limit: limit, isolated: job["sessionTarget"] == .string("isolated"))
        }

        // Leave scripts, shell commands, shared sessions and external delivery
        // in OpenClaw. The app's review sheet cannot describe those effects.
        guard job["agentId"]?.string == row.id, job["payload"]?.object?["kind"] == .string("agentTurn"),
              job["sessionTarget"] == .string("isolated"), job["delivery"]?.object?["mode"] == .string("none"),
              job["canManage"] != .boolean(false), let revision = job["configRevision"]?.string,
              ["at", "every", "cron"].contains(job["schedule"]?.object?["kind"]?.string ?? "")
        else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        var payload = key
        let action = path.count == 5 ? path[4] : ""
        switch (request.method, action) {
        case (.post, "trigger"):
            payload["mode"] = .string("force")
            let receipt = try await call("cron.run", payload).object
            guard receipt?["enqueued"] == .boolean(true) || receipt?["ran"] == .boolean(true) else {
                throw WorkspaceClientError.rejected(code: "run_not_started")
            }
            // Admission is different from completion. Show the actual current state.
            guard let current = try await call("cron.get", key).object,
                  current["id"] == .string(id), Self.belongs(current, to: row) else {
                throw WorkspaceClientError.outcomeUnknown
            }
            return try Self.task(current, profile: profile)
        case (.delete, ""):
            payload["expectedConfigRevision"] = .string(revision)
            let result = try await call("cron.remove", payload)
            guard result.object?["removed"] == .boolean(true) else { throw WorkspaceClientError.outcomeUnknown }
            return .object(["ok": .boolean(true)])
        case (.post, "pause"), (.post, "resume"):
            payload["patch"] = .object(["enabled": .boolean(action == "resume")])
        case (.put, ""):
            guard let fields = request.body?["updates"]?.object else { throw WorkspaceClientError.invalidRequest }
            payload["patch"] = .object(try Self.schedulePatch(fields, previous: job))
        default: return nil
        }
        payload["expectedConfigRevision"] = .string(revision)
        let updated = try await call("cron.update", payload).object
        guard let updated, updated["id"] == .string(id), Self.belongs(updated, to: row) else {
            throw WorkspaceClientError.outcomeUnknown
        }
        return try Self.task(updated, profile: profile, requested: request.body?["updates"]?.object?["schedule"]?.string)
    }

    private static func belongs(_ job: Object, to row: Agent) -> Bool {
        if let effective = job["effectiveAgentId"] { return effective == .string(row.id) }
        if let id = job["agentId"] { return id == .string(row.id) }
        if let key = job["sessionKey"]?.string { return key.hasPrefix("agent:" + row.id + ":") }
        return row.profile == "default"
    }

    private func scheduleList(_ row: Agent) async throws -> JSON {
        var result: [JSON] = []
        var offset = 0
        var seen = Set<String>()
        var revision: JSON?
        repeat {
            let page = try await call("cron.list", ["agentId": .string(row.id),
                "includeDisabled": .boolean(true), "offset": .integer(offset), "limit": .integer(200)]).object
            guard page?["offset"]?.integer == offset,
                  revision == nil || page?["snapshotRevision"] == revision else { throw WorkspaceClientError.conflict }
            revision = page?["snapshotRevision"]
            let jobs = try Self.rows(page?["jobs"])
            guard offset + jobs.count <= 500 else { throw WorkspaceClientError.capacityExceeded }
            for job in jobs where Self.belongs(job, to: row) {
                guard let id = job["id"]?.string, seen.insert(id).inserted else { throw WorkspaceClientError.conflict }
                result.append(try Self.task(job, profile: row.profile))
            }
            if page?["hasMore"] == .boolean(false) { break }
            guard !jobs.isEmpty, page?["nextOffset"]?.integer == offset + jobs.count else {
                throw WorkspaceClientError.invalidResponse
            }
            offset += jobs.count
        } while true
        return .object(["jobs": .array(result)])
    }

    private static func task(_ job: Object, profile: String, requested: String? = nil) throws -> JSON {
        guard let id = job["id"]?.string, let name = job["name"]?.string, let enabled = job["enabled"]?.boolean,
              let schedule = job["schedule"]?.object, let payload = job["payload"]?.object,
              let kind = schedule["kind"]?.string else { throw WorkspaceClientError.invalidResponse }
        let expression: JSON
        switch kind {
        case "at": expression = .object(["kind": .string("once"), "run_at": .string(try required(schedule["at"]))])
        case "every":
            guard let ms = schedule["everyMs"]?.integer, ms > 0 else { throw WorkspaceClientError.invalidResponse }
            if let requested, interval(requested) == ms {
                // Bighelp verifies the original unit on write (1h vs 60m).
                expression = .string(requested)
            } else {
                let minutes: JSON = ms % 60000 == 0 ? .integer(ms / 60000) : .number(Double(ms) / 60000)
                expression = .object(["kind": .string("interval"), "minutes": minutes])
            }
        case "cron": expression = .object(["kind": .string("cron"), "expr": .string(try required(schedule["expr"]))])
        default: expression = .string("OpenClaw " + kind)
        }
        let state = job["state"]?.object ?? [:]
        let last = state["lastRunStatus"] ?? state["lastStatus"]
        let status: String
        if state["runningAtMs"]?.number != nil { status = "running" }
        else if last == .string("error") { status = "error" }
        else if state["oneShotEnded"] == .boolean(true) { status = "completed" }
        else { status = enabled ? "scheduled" : "paused" }
        let local = job["delivery"]?.object?["mode"] == .string("none")
        var task: Object = ["id": .string(id), "name": .string(name), "profile": .string(profile),
            "schedule": expression, "enabled": .boolean(enabled), "state": .string(status),
            "deliver": .string(local ? "local" : "OpenClaw"),
            "prompt": payload["message"] ?? payload["text"] ?? .string(""),
            "no_agent": .boolean(payload["kind"] != .string("agentTurn"))]
        task["last_status"] = last
        task["last_error"] = state["lastError"]
        task["last_run_at"] = state["lastRunAtMs"]?.number.map { .number($0 / 1000) }
        task["next_run_at"] = state["nextRunAtMs"]?.number.map { .number($0 / 1000) }
        if let model = payload["model"]?.string {
            let parsed = splitModel(model)
            task["model"] = .string(parsed.id)
            if !parsed.provider.isEmpty { task["provider"] = .string(parsed.provider) }
        }
        return .object(task)
    }

    private static func interval(_ raw: String) -> Int? {
        guard raw.hasPrefix("every "), let unit = raw.last, let amount = Int(raw.dropFirst(6).dropLast()),
              let factor = ["m": 60000, "h": 3600000, "d": 86400000, "w": 604800000][String(unit)],
              amount > 0 && amount <= 8_640_000_000_000_000 / factor else { return nil }
        return amount * factor
    }

    private static func schedulePatch(_ fields: Object, previous: Object?) throws -> Object {
        guard Set(fields.keys).isSubset(of: ["name", "prompt", "schedule", "deliver", "paused"]),
              fields["deliver"] == .string("local") else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        let name = try required(fields["name"]), prompt = try required(fields["prompt"])
        let raw = try required(fields["schedule"])
        var schedule: Object
        if let ms = interval(raw) {
            schedule = ["kind": .string("every"), "everyMs": .integer(ms)]
            if previous?["schedule"]?.object?["everyMs"] == .integer(ms) {
                schedule["anchorMs"] = previous?["schedule"]?.object?["anchorMs"]
            }
        } else if ISO8601DateFormatter().date(from: raw) != nil {
            schedule = ["kind": .string("at"), "at": .string(raw)]
        } else if raw.split(separator: " ").count == 5, raw.utf8.count <= 2048 {
            schedule = ["kind": .string("cron"), "expr": .string(raw)]
            schedule["tz"] = previous?["schedule"]?.object?["kind"] == .string("cron")
                ? previous?["schedule"]?.object?["tz"] : .string(TimeZone.current.identifier)
            schedule["staggerMs"] = previous?["schedule"]?.object?["staggerMs"] ?? .integer(0)
        } else { throw WorkspaceClientError.invalidRequest }
        var patch: Object = ["name": .string(name), "schedule": .object(schedule),
            "payload": .object(["kind": .string("agentTurn"), "message": .string(prompt)]),
            "delivery": .object(["mode": .string("none")])]
        if let paused = fields["paused"]?.boolean { patch["enabled"] = .boolean(!paused) }
        if previous == nil || previous?["schedule"]?.object?["kind"] != schedule["kind"] {
            patch["deleteAfterRun"] = .boolean(false)
        }
        return patch
    }

    /// Cron runs are not editable chat sessions. Give each a distinct local
    /// identifier and retain only the bindings in a bounded recent history.
    struct ScheduledRun {
        let key: String
        let profile: String
        let row: Object
        let history: Object?
    }

    func scheduledRun(sessionID: String, profile: String) -> ScheduledRun? {
        guard let run = runBindings[sessionID], run.profile == profile else { return nil }
        return run
    }

    func scheduledHistory(sessionID: String, profile: String, key: String, cursor: JSON?) async throws -> Object? {
        guard sessionID.hasPrefix("cron.") else { return nil }
        guard let run = scheduledRun(sessionID: sessionID, profile: profile), run.key == key,
              var params = run.history else { throw WorkspaceClientError.rejected(code: "not_found") }
        params["cursor"] = cursor
        params["limit"] = .integer(200)
        // cron.history binds its cursor to the exact job/run and retains access
        // after OpenClaw has pruned the regular chat session record.
        let page = try await call("cron.history", params).object
        guard let messages = page?["messages"]?.array, messages.count <= 200 else {
            throw WorkspaceClientError.invalidResponse
        }
        var result: Object = ["sessionKey": .string(key), "sessionId": .string(sessionID), "messages": .array(messages)]
        result["olderCursor"] = page?["nextCursor"]
        return result
    }

    private func runs(_ row: Agent, id: String, limit: Int, isolated: Bool) async throws -> JSON {
        let response = try await call("cron.runs", ["agentId": .string(row.id), "id": .string(id),
            "limit": .integer(limit), "sortDir": .string("desc")])
        let entries = try Self.rows(response.object?["entries"])
        guard entries.count <= limit else { throw WorkspaceClientError.invalidResponse }
        let runs: [JSON] = entries.compactMap { entry in
            guard entry["jobId"]?.string == id, let end = entry["ts"]?.number else { return nil }
            let key = entry["sessionKey"]?.string
            guard key?.hasPrefix("agent:" + row.id + ":") != false else { return nil }
            let start = entry["runAtMs"]?.number ?? end
            let selector: Object
            let discriminator: String
            if let runID = entry["runId"]?.string, !runID.isEmpty {
                selector = ["runId": .string(runID)]
                discriminator = "run-" + runID
            } else if let time = entry["runAtMs"]?.integer {
                selector = ["runAtMs": .integer(time)]
                discriminator = "at-" + String(time)
            } else { return nil }
            let token = String(id.utf8.count) + "-" + id + discriminator
            let run = "cron." + Data(token.utf8).base64EncodedString()
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "=", with: "")
            guard run.utf8.count <= 240 else { return nil }
            var result: Object = ["id": .string(run), "profile": .string(row.profile), "source": .string("cron"),
                "is_active": .boolean(false), "started_at": .number(start / 1000), "ended_at": .number(end / 1000),
                "last_active": .number(end / 1000)]
            result["preview"] = (entry["summary"] ?? entry["error"])?.string.map { .string(String($0.prefix(2048))) }
            result["title"] = entry["jobName"]
            result["model"] = entry["model"]
            var history = selector
            history["id"] = .string(id)
            // Custom and main sessions may include unrelated conversations.
            let ownRun = isolated && (key?.hasPrefix("agent:\(row.id):cron:\(id):run:") != false)
            runBindings[run] = ScheduledRun(key: key ?? run, profile: row.profile, row: result,
                history: ownRun ? history : nil)
            recentRunIDs.removeAll { $0 == run }
            recentRunIDs.append(run)
            if recentRunIDs.count > 500 { runBindings[recentRunIDs.removeFirst()] = nil }
            return .object(result)
        }
        return .object(["runs": .array(runs), "limit": .integer(limit)])
    }
}
