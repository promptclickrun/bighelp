import Foundation

// MARK: - OpenClaw schedules

extension OpenClawWorkspace {
    /// The editor offers only models configured for this bot. Do not forward
    /// credential or endpoint fields from the model catalog.
    func scheduleModels(_ profile: String) async throws -> [String] {
        let id = try await agentID(profile)
        let response = try await call("models.list", ["agentId": .string(id), "view": .string("configured"),
                                                       "includeDetails": .boolean(true)])
        var values = Set<String>()
        for row in try Self.rows(response.object?["models"]) {
            guard row["available"] != .boolean(false), row["manualSelectionAllowed"] != .boolean(false),
                  let provider = row["provider"]?.string, let model = row["id"]?.string,
                  (1...128).contains(provider.utf8.count), (1...256).contains(model.utf8.count),
                  !provider.contains("/"), Self.validModel(provider + "/" + model) else { continue }
            values.insert(provider + "/" + model)
        }
        return values.sorted()
    }

    private static func validModel(_ name: String) -> Bool {
        !name.contains("://") && !name.contains("..") && name.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || "/_+.-:".contains($0))
        }
    }

    func schedules(_ request: DirectHermesHTTPRequest, path: [String], profile: String,
                   query: [String: String]) async throws -> JSON? {
        if request.path == "/api/cron/delivery-targets", request.method == .get {
            var targets: [JSON] = [.object(["id": .string("local"), "name": .string("Save the result"),
                                            "home_target_set": .boolean(true)])]
            // Only advertise channel IDs. Account properties, credentials and
            // destinations stay on the computer until the operator chooses one.
            for id in await scheduleChannels().prefix(63) {
                targets.append(.object(["id": .string(id), "name": .string(id), "home_target_set": .boolean(false)]))
            }
            return .object(["targets": .array(targets)])
        }
        guard path.starts(with: ["api", "cron", "jobs"]), path.count <= 5 else { return nil }
        let row = try await agent(profile)
        if path.count == 3 {
            switch request.method {
            case .get: return try await scheduleList(row)
            case .post:
                guard canEditNativeSchedules else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
                guard let body = request.body else { throw WorkspaceClientError.invalidRequest }
                var params = try await schedulePatch(body, previous: nil, profile: profile)
                params["agentId"] = .string(row.id)
                params["wakeMode"] = .string("now")
                let added = try await call("cron.add", params)
                guard let job = added.object, Self.belongs(job, to: row), job["agentId"] == params["agentId"],
                      Self.saved(job, patch: params, previous: nil) else {
                    throw WorkspaceClientError.outcomeUnknown
                }
                return try taskProjection(job, profile: row.profile, requested: body["schedule"]?.string)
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
            if path.count == 4 { return try taskProjection(job, profile: profile) }
            guard path[4] == "runs", let limit = Int(query["limit"] ?? "20"), (1...100).contains(limit)
            else { throw WorkspaceClientError.invalidRequest }
            return try await runs(row, id: id, limit: limit, isolated: job["sessionTarget"] == .string("isolated"))
        }

        guard Self.manageable(job),
              let revision = job["configRevision"]?.string, !revision.isEmpty else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        let expected = query["expected_revision"] ?? request.body?["updates"]?.object?["openclaw_schedule"]?.object?["revision"]?.string
        guard expected == revision else { throw WorkspaceClientError.conflict }
        var payload = key
        let action = path.count == 5 ? path[4] : ""
        guard action == "trigger" ? canRunNativeSchedules : canEditNativeSchedules else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        // Pausing and deleting are safe even for job types Bighelp does not
        // edit or run. The Gateway still enforces ownership and scope.
        if request.method != .delete && action != "pause" {
            guard Self.supportsExecution(job) else {
                throw WorkspaceClientError.unavailable(.unsupportedOperation)
            }
        }
        if request.method == .put, !Self.editable(job) {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        switch (request.method, action) {
        case (.post, "trigger"):
            payload["mode"] = .string("force")
            let receipt = try await call("cron.run", payload).object
            guard receipt?["enqueued"] == .boolean(true) || receipt?["ran"] == .boolean(true) else {
                throw WorkspaceClientError.rejected(code: "run_not_started")
            }
            // Admission is different from completion. Show the actual current state.
            guard let current = try await call("cron.get", key).object,
                  current["id"] == .string(id), Self.belongs(current, to: row),
                  Self.sameOwner(current, job), current["configRevision"] == .string(revision) else {
                throw WorkspaceClientError.outcomeUnknown
            }
            return try taskProjection(current, profile: profile)
        case (.delete, ""):
            payload["expectedConfigRevision"] = .string(revision)
            let result = try await call("cron.remove", payload)
            guard result.object?["removed"] == .boolean(true) else { throw WorkspaceClientError.outcomeUnknown }
            return .object(["ok": .boolean(true)])
        case (.post, "pause"), (.post, "resume"):
            payload["patch"] = .object(["enabled": .boolean(action == "resume")])
        case (.put, ""):
            guard let fields = request.body?["updates"]?.object else { throw WorkspaceClientError.invalidRequest }
            payload["patch"] = .object(try await schedulePatch(fields, previous: job, profile: profile))
        default: return nil
        }
        payload["expectedConfigRevision"] = .string(revision)
        let updated = try await call("cron.update", payload).object
        guard let updated, updated["id"] == .string(id), Self.belongs(updated, to: row),
              let patch = payload["patch"]?.object, Self.saved(updated, patch: patch, previous: job),
              let current = try await call("cron.get", key).object,
              current["id"] == .string(id), Self.belongs(current, to: row),
              current["configRevision"] == updated["configRevision"],
              Self.saved(current, patch: patch, previous: job) else {
            throw WorkspaceClientError.outcomeUnknown
        }
        return try taskProjection(current, profile: profile, requested: request.body?["updates"]?.object?["schedule"]?.string)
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
                result.append(try taskProjection(job, profile: row.profile))
            }
            if page?["hasMore"] == .boolean(false) { break }
            guard !jobs.isEmpty, page?["nextOffset"]?.integer == offset + jobs.count else {
                throw WorkspaceClientError.invalidResponse
            }
            offset += jobs.count
        } while true
        return .object(["jobs": .array(result)])
    }

    private func taskProjection(_ job: Object, profile: String, requested: String? = nil) throws -> JSON {
        try Self.task(job, profile: profile, requested: requested,
                      canEdit: canEditNativeSchedules, canRun: canRunNativeSchedules)
    }

    private static func task(_ job: Object, profile: String, requested: String? = nil,
                             canEdit: Bool, canRun: Bool) throws -> JSON {
        guard let id = job["id"]?.string, let name = job["name"]?.string, let enabled = job["enabled"]?.boolean,
              let schedule = job["schedule"]?.object, let payload = job["payload"]?.object,
              let kind = schedule["kind"]?.string else { throw WorkspaceClientError.invalidResponse }
        let expression: JSON
        switch kind {
        case "at":
            let saved = try required(schedule["at"])
            if let requested, let date = scheduleDate(requested), scheduleDate(saved) == date {
                expression = .string(requested)
            } else { expression = .object(["kind": .string("once"), "run_at": .string(saved)]) }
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
        else if state["oneShotEnded"] == .boolean(true) { status = "completed" }
        else if !enabled { status = "paused" }
        else if last == .string("error") { status = "error" }
        else { status = enabled ? "scheduled" : "paused" }
        let local = job["delivery"]?.object?["mode"] == .string("none")
            || (job["delivery"] == nil && payload["kind"] == .string("systemEvent"))
        var task: Object = ["id": .string(id), "name": .string(name), "profile": .string(profile),
            "schedule": expression, "enabled": .boolean(enabled), "state": .string(status),
            "deliver": .string(local ? "local" : "OpenClaw"),
            "prompt": payload["message"] ?? payload["text"] ?? .string(""),
            "no_agent": .boolean(false)]
        task["openclaw_kind"] = payload["kind"]
        task["openclaw_revision"] = job["configRevision"]
        task["openclaw_shared"] = .boolean(job["sessionTarget"] != .string("isolated"))
        task["openclaw_destination"] = .string(existingDeliverySummary(job))
        let tools = payload["toolsAllow"]?.array
        task["openclaw_tools"] = .boolean(tools?.isEmpty != true)
        task["openclaw_managed"] = .boolean(manageable(job) && (canEdit || canRun))
        task["openclaw_controls"] = .boolean(canEdit)
        task["openclaw_editable"] = .boolean(canEdit && editable(job))
        task["openclaw_delivery_editable"] = .boolean(deliveryEditable(job))
        task["openclaw_runnable"] = .boolean(canRun && supportsExecution(job))
        task["openclaw_resumable"] = .boolean(canEdit && supportsExecution(job))
        task["openclaw_reauthorization"] = .boolean(job["reauthorizationRequired"] == .boolean(true))
        task["openclaw_failure_policy"] = .boolean(job["failureAlert"] != nil && job["failureAlert"] != .boolean(false)
            || job["delivery"]?.object?["failureDestination"] != nil)
        if kind == "cron", let zone = schedule["tz"]?.string, TimeZone(identifier: zone) != nil {
            task["openclaw_timezone"] = .string(zone)
        }
        task["last_status"] = last
        task["last_error"] = state["lastError"]?.string.map { .string(Self.schedulePreview($0)) }
        task["last_run_at"] = state["lastRunAtMs"]?.number.map { .number($0 / 1000) }
        task["next_run_at"] = state["nextRunAtMs"]?.number.map { .number($0 / 1000) }
        if let model = payload["model"]?.string, validModel(model) {
            let parsed = splitModel(model)
            task["model"] = .string(parsed.id)
            if !parsed.provider.isEmpty { task["provider"] = .string(parsed.provider) }
        }
        return .object(task)
    }

    private static func schedulePreview(_ value: String) -> String {
        HermesLogRedactor.redact(String(value.prefix(2_048))).replacingOccurrences(
            of: #"https?://[^\s<>]+"#, with: "[link]", options: .regularExpression)
    }

    private static func scheduleDate(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let value = formatter.date(from: raw) { return value }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: raw)
    }

    private static func interval(_ raw: String) -> Int? {
        guard raw.hasPrefix("every "), let unit = raw.last, let amount = Int(raw.dropFirst(6).dropLast()),
              let factor = ["m": 60000, "h": 3600000, "d": 86400000, "w": 604800000][String(unit)],
              amount > 0 && amount <= 8_640_000_000_000_000 / factor else { return nil }
        return amount * factor
    }

    private func scheduleChannels() async -> [String] {
        guard let platforms = try? await channels().object?["platforms"]?.array else { return [] }
        return platforms.compactMap { entry in
            guard let row = entry.object, let id = row["id"]?.string, id != "local",
                  id.wholeMatch(of: /[a-z][a-z0-9_-]{0,63}/) != nil,
                  row["configured"] == .boolean(true), row["enabled"] == .boolean(true) else { return nil }
            return id
        }
    }

    private static func webhookHost(_ target: String) -> String? {
        guard target.utf8.count <= 2048, let url = URLComponents(string: target),
              url.scheme == "https", url.user == nil, url.password == nil,
              url.fragment == nil, let host = url.host, host.contains("."), !host.hasSuffix(".local"),
              host.wholeMatch(of: /[a-zA-Z0-9.-]+/) != nil, host.last?.isLetter == true else { return nil }
        return host
    }

    /// Never display webhook paths, query strings, account settings, command
    /// arguments, environment variables or stored JavaScript in the task list.
    private static func deliverySummary(_ delivery: Object?) -> String? {
        switch delivery?["mode"]?.string {
        case "none": return "Local only"
        case "announce":
            guard let channel = delivery?["channel"]?.string, channel.wholeMatch(of: /[a-z][a-z0-9_-]{0,63}/) != nil,
                  let to = delivery?["to"]?.string, to.wholeMatch(of: /[a-zA-Z0-9+@_.:#-]{1,256}/) != nil else { return nil }
            return "\(channel) · \(to)"
        case "webhook":
            guard let to = delivery?["to"]?.string, let host = webhookHost(to) else { return nil }
            return "Webhook · " + host
        default: return nil
        }
    }

    private static func existingDeliverySummary(_ job: Object) -> String {
        let delivery = job["delivery"]?.object
        if let summary = deliverySummary(delivery) { return summary }
        if delivery == nil, job["payload"]?.object?["kind"] == .string("systemEvent") {
            return "Saved conversation"
        }
        if delivery?["mode"] == .string("announce"), delivery?["channel"] == .string("last") {
            return "Last conversation destination"
        }
        // Never expose a raw token, account identifier, or URL query. Native
        // announce jobs may resolve the destination from their saved context.
        return "Saved Gateway destination"
    }

    private static func manageable(_ job: Object) -> Bool {
        job["canManage"] != .boolean(false) && job["configRevision"]?.string?.isEmpty == false
    }

    private static func supportsExecution(_ job: Object) -> Bool {
        guard manageable(job), job["reauthorizationRequired"] != .boolean(true),
              let session = job["sessionTarget"]?.string,
              ["at", "every", "cron"].contains(job["schedule"]?.object?["kind"]?.string ?? "") else { return false }
        switch job["payload"]?.object?["kind"]?.string {
        case "agentTurn": return ["isolated", "current", "main"].contains(session) || session.hasPrefix("session:")
        case "systemEvent": return session == "main"
        case "command", "script": return session == "isolated"
        default: return false
        }
    }

    private static func editable(_ job: Object) -> Bool {
        supportsExecution(job)
    }

    private static func deliveryEditable(_ job: Object) -> Bool {
        let fields = job["delivery"]?.object ?? [:]
        guard Set(fields.keys).isSubset(of: ["mode", "channel", "to"]) else { return false }
        if fields.isEmpty { return true }
        switch fields["mode"]?.string {
        case "none", "announce": return true
        case "webhook": return deliverySummary(fields) != nil
        default: return false
        }
    }

    private static func sameOwner(_ job: Object, _ previous: Object) -> Bool {
        ["agentId", "effectiveAgentId", "ownerProfileId", "sessionKey", "sessionTarget"].allSatisfy {
            job[$0] == previous[$0]
        }
    }

    private static func saved(_ job: Object, patch: Object, previous: Object?) -> Bool {
        let before = previous?["payload"]?.object
        let written = patch["payload"]?.object
        let after = job["payload"]?.object
        if let previous, !sameOwner(job, previous) { return false }
        guard job["sessionTarget"] == (patch["sessionTarget"] ?? previous?["sessionTarget"]),
              job["agentId"] == (patch["agentId"] ?? previous?["agentId"]),
              patch["enabled"] == nil || job["enabled"] == patch["enabled"],
              patch["name"] == nil || job["name"] == patch["name"],
              after?["toolsAllow"] == (before?["toolsAllow"] ?? written?["toolsAllow"]) else { return false }
        // Partial native payload patches must retain every old field not
        // explicitly changed, including model policy, budgets and command args.
        for key in Set((before ?? [:]).keys).union((written ?? [:]).keys) {
            let expected = written?[key] ?? before?[key]
            if after?[key] != expected && !(expected == .null && after?[key] == nil) { return false }
        }
        if let schedule = patch["schedule"]?.object {
            guard let actual = job["schedule"]?.object else { return false }
            for (key, value) in schedule {
                if key == "at", let first = value.string, let second = actual[key]?.string,
                   scheduleDate(first) == scheduleDate(second) { continue }
                guard actual[key] == value else { return false }
            }
        } else if previous != nil, job["schedule"] != previous?["schedule"] { return false }
        let delivery = job["delivery"]?.object
        if let change = patch["delivery"]?.object {
            guard delivery?["mode"] == change["mode"] else { return false }
            if change["mode"] != .string("none"), delivery?["to"] != change["to"] { return false }
            if change["mode"] == .string("announce"), delivery?["channel"] != change["channel"] { return false }
        } else if job["delivery"] != previous?["delivery"] { return false }
        if let previous {
            for key in ["failureAlert", "deleteAfterRun", "wakeMode", "description", "activeHours"] where patch[key] == nil {
                guard job[key] == previous[key] else { return false }
            }
        }
        return true
    }

    private func scheduleDelivery(_ config: Object, previous: Object?) async throws -> JSON? {
        let mode = config["mode"]?.string ?? (previous == nil ? "none" : "keep")
        if let previous, mode != "keep", !Self.deliveryEditable(previous) {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        var delivery: Object = ["mode": .string(mode)]
        switch mode {
        case "keep" where previous != nil: return nil
        case "none": break
        case "announce":
            let channel = try Self.required(config["channel"])
            guard await scheduleChannels().contains(channel) else { throw WorkspaceClientError.invalidRequest }
            delivery["channel"] = .string(channel)
            delivery["to"] = config["to"]
        case "webhook":
            let text = try Self.required(config["to"])
            guard !text.contains("?"), !text.contains("\\"), Self.webhookHost(text) != nil else {
                throw WorkspaceClientError.invalidRequest
            }
            delivery["to"] = .string(text)
        default: throw WorkspaceClientError.invalidRequest
        }
        guard Self.deliverySummary(delivery) != nil else { throw WorkspaceClientError.invalidRequest }
        return .object(delivery)
    }

    private func schedulePatch(_ fields: Object, previous: Object?, profile: String) async throws -> Object {
        guard Set(fields.keys).isSubset(of: ["name", "prompt", "schedule", "deliver", "paused",
                                            "timezone", "model", "allow_bot_tools", "openclaw_schedule"]),
              fields["deliver"] == .string("local") else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        let name = try Self.required(fields["name"]), raw = try Self.required(fields["schedule"])
        let config = fields["openclaw_schedule"]?.object ?? [:]
        let kind = config["kind"]?.string ?? previous?["payload"]?.object?["kind"]?.string ?? "agentTurn"
        guard fields["openclaw_schedule"] == nil || fields["openclaw_schedule"]?.object != nil,
              Set(config.keys).isSubset(of: ["kind", "mode", "to", "channel", "revision", "acknowledged"]),
              previous == nil || previous?["payload"]?.object?["kind"] == .string(kind),
              previous == nil || fields["allow_bot_tools"] == nil,
              kind == "agentTurn" || fields["model"] == nil else { throw WorkspaceClientError.invalidRequest }
        let delivery = try await scheduleDelivery(config, previous: previous)
        let advanced = kind != "agentTurn" || (delivery?.object?["mode"] ?? previous?["delivery"]?.object?["mode"]) != .string("none")
            || (previous != nil && previous?["sessionTarget"] != .string("isolated"))
        guard !advanced || config["acknowledged"] == .boolean(true) else { throw WorkspaceClientError.invalidRequest }
        let text = fields["prompt"]?.string ?? ""
        var turn: Object = ["kind": .string(kind)]
        switch kind {
        case "agentTurn":
            let message = try Self.required(fields["prompt"])
            if previous?["payload"]?.object?["message"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) != message {
                turn["message"] = .string(message)
            }
        case "systemEvent":
            let message = try Self.required(fields["prompt"])
            if previous?["payload"]?.object?["text"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) != message {
                turn["text"] = .string(message)
            }
        case "script":
            guard text.utf8.count <= 65536, !text.isEmpty || previous != nil else { throw WorkspaceClientError.invalidRequest }
            if !text.isEmpty { turn["script"] = .string(text) }
        case "command":
            guard fields["allow_bot_tools"] != .boolean(true) else { throw WorkspaceClientError.invalidRequest }
            if !text.isEmpty || previous == nil {
                guard let argv = try? JSONDecoder().decode([String].self, from: Data(text.utf8)),
                      (1...128).contains(argv.count), argv.first?.isEmpty == false,
                      argv.allSatisfy({ !$0.contains("\0") && $0.utf8.count <= 8192 }) else {
                    throw WorkspaceClientError.invalidRequest
                }
                turn["argv"] = .array(argv.map(JSON.string))
            }
        default: throw WorkspaceClientError.invalidRequest
        }
        // Commands are host processes outside agent tool policy. All other
        // new jobs default to an explicit empty cap. Edits retain the old cap.
        if previous == nil && kind != "command" {
            turn["toolsAllow"] = fields["allow_bot_tools"] == .boolean(true) ? .array([.string("*")]) : .array([])
        }
        if let value = fields["model"], value != previous?["payload"]?.object?["model"] {
            if value == .null && previous != nil { turn["model"] = .null }
            else {
                let model = try Self.required(value)
                guard try await scheduleModels(profile).contains(model) else { throw WorkspaceClientError.invalidRequest }
                turn["model"] = .string(model)
            }
        }
        var schedule: Object
        let oldSchedule = previous?["schedule"]?.object
        let unchanged: Bool
        switch oldSchedule?["kind"]?.string {
        case "every":
            let ms = oldSchedule?["everyMs"]?.integer
            let minutes = ms.map { $0 % 60_000 == 0 ? String($0 / 60_000) : String(Double($0) / 60_000) }
            unchanged = (ms != nil && ms == Self.interval(raw)) || minutes.map { "every " + $0 + "m" } == raw
        case "at":
            unchanged = Self.scheduleDate(raw) != nil && Self.scheduleDate(raw) == oldSchedule?["at"]?.string.flatMap(Self.scheduleDate)
        case "cron":
            unchanged = oldSchedule?["expr"] == .string(raw)
                && (fields["timezone"] == nil || fields["timezone"] == oldSchedule?["tz"])
        default: unchanged = false
        }
        if unchanged, let oldSchedule {
            schedule = oldSchedule
        } else if let ms = Self.interval(raw) {
            schedule = ["kind": .string("every"), "everyMs": .integer(ms)]
            if previous?["schedule"]?.object?["everyMs"] == .integer(ms) {
                schedule["anchorMs"] = previous?["schedule"]?.object?["anchorMs"]
            }
        } else if Self.scheduleDate(raw) != nil {
            schedule = ["kind": .string("at"), "at": .string(raw)]
        } else if [5, 6].contains(raw.split(separator: " ").count), raw.utf8.count <= 2048 {
            schedule = ["kind": .string("cron"), "expr": .string(raw)]
            if let requested = fields["timezone"] {
                guard let zone = requested.string, TimeZone(identifier: zone) != nil else {
                    throw WorkspaceClientError.invalidRequest
                }
                schedule["tz"] = .string(zone)
            } else {
                schedule["tz"] = previous?["schedule"]?.object?["kind"] == .string("cron")
                    ? previous?["schedule"]?.object?["tz"] : .string(TimeZone.current.identifier)
            }
            schedule["staggerMs"] = previous?["schedule"]?.object?["staggerMs"] ?? .integer(0)
        } else { throw WorkspaceClientError.invalidRequest }
        var patch: Object = ["name": .string(name)]
        if !unchanged {
            if let oldSchedule {
                let supported: Set<String> = ["kind", "at", "everyMs", "anchorMs", "expr", "tz", "staggerMs"]
                guard Set(oldSchedule.keys).isSubset(of: supported) else {
                    throw WorkspaceClientError.unavailable(.unsupportedOperation)
                }
            }
            patch["schedule"] = .object(schedule)
        }
        if turn.count > 1 { patch["payload"] = .object(turn) }
        patch["delivery"] = delivery
        if previous == nil { patch["sessionTarget"] = .string(kind == "systemEvent" ? "main" : "isolated") }
        if let paused = fields["paused"]?.boolean { patch["enabled"] = .boolean(!paused) }
        if previous == nil && advanced { patch["enabled"] = .boolean(false) }
        if previous == nil {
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
            result["preview"] = (entry["summary"] ?? entry["error"])?.string.map { .string(Self.schedulePreview($0)) }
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
