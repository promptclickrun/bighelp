import Foundation

extension OpenClawGateway {
    /// usage.status belongs to the computer. The agent identifies which view
    /// requested it. Never pass a profile or provider credential to this RPC.
    func providerUsage(_ payload: Object) async throws -> Object {
        guard methods.contains("usage.status") else { throw WorkspaceClientError.transportUnavailable }
        guard Set(payload.keys).isSubset(of: ["agentId", "refresh"]),
              payload["refresh"] == nil || payload["refresh"]?.boolean != nil,
              let profile = payload["agentId"]?.string else { throw WorkspaceClientError.invalidRequest }
        _ = try await workspace.agentID(profile)
        guard let status = try await call("usage.status", [:]).object else { throw WorkspaceClientError.invalidResponse }
        let rows = try OpenClawWorkspace.rows(status["providers"])
        guard rows.count <= 64 else { throw WorkspaceClientError.capacityExceeded }
        let formatter = ISO8601DateFormatter()
        func instant(_ value: JSON?) -> JSON? {
            guard let ms = value?.number, ms.isFinite, (1...253_402_300_799_999).contains(ms) else { return nil }
            return .string(formatter.string(from: Date(timeIntervalSince1970: ms / 1000)))
        }
        var seen = Set<String>()
        let providers: [JSON] = rows.compactMap { item in
            guard let id = Self.usageLabel(item["provider"], limit: 128),
                  OpenClawAdministration.validName(id, max: 128), seen.insert(id).inserted else { return nil }
            var labels = Set<String>()
            let windows: [JSON] = (item["windows"]?.array ?? []).prefix(12).compactMap { value in
                guard let row = value.object, let name = Self.usageLabel(row["label"], limit: 80),
                      let percent = row["usedPercent"]?.number, percent.isFinite, percent >= 0 else { return nil }
                let group = Self.usageLabel(row["groupLabel"], limit: 40)
                let label = group.map { $0 + " · " + name } ?? name
                guard label.count <= 80, labels.insert(label).inserted else { return nil }
                var window: Object = ["label": .string(label), "usedPercent": .number(min(100, percent))]
                window["resetsAt"] = instant(row["resetAt"])
                return .object(window)
            }
            // Account names, addresses, auth profile IDs, free-form provider
            // diagnostics, URLs and billing history never enter the app report.
            let failed = item["error"]?.string?.isEmpty == false
            var result: Object = [
                "id": .string(id), "name": .string(Self.usageLabel(item["displayName"], limit: 128) ?? id),
                "windows": .array(windows), "status": .string(failed ? "error" : windows.isEmpty ? "notShared" : "ok")
            ]
            if failed { result["message"] = .string("OpenClaw couldn’t read this provider’s limits.") }
            result["plan"] = Self.usageLabel(item["plan"], limit: 60).map(JSON.string)
            return .object(result)
        }
        var result: Object = ["providers": .array(providers), "agentId": .string(profile)]
        result["fetchedAt"] = instant(status["updatedAt"])
        result["cached"] = status["refreshing"]?.boolean.map(JSON.boolean)
        return result
    }

    static func usageLabel(_ value: JSON?, limit: Int) -> String? {
        guard let text = value?.string?.trimmingCharacters(in: .whitespaces), !text.isEmpty,
              text.utf8.count <= limit, !text.contains("@"), !text.contains("://"),
              text.rangeOfCharacter(from: .controlCharacters) == nil,
              !text.localizedCaseInsensitiveContains("bearer "), HermesLogRedactor.redact(text) == text else { return nil }
        return text
    }

    func usageActivity(_ payload: Object) async throws -> Object {
        guard methods.contains("sessions.usage") else { throw WorkspaceClientError.transportUnavailable }
        guard Set(payload.keys).isSubset(of: ["agentId", "days"]), let profile = payload["agentId"]?.string,
              let days = payload["days"]?.integer else { throw WorkspaceClientError.invalidRequest }
        let report = try await workspace.usage(profile, days: days)
        guard let activity = report.object?["activity"]?.object else { throw WorkspaceClientError.transportUnavailable }
        return activity
    }

    /// Aggregates cover more than the paginated sessions array. It cannot give
    /// reliable counts of sessions started in each local hour.
    static func usageActivityProjection(_ aggregates: Object) -> Object {
        var activity: Object = [:]
        if let count = aggregates["messages"]?.object?["total"]?.integer, count >= 0 {
            activity["messages"] = .integer(count)
        }
        guard let rows = aggregates["modelDaily"]?.array, rows.count <= 4_000 else {
            activity["truncated"] = .boolean(true)
            return activity
        }
        let days: [JSON] = rows.compactMap { value in
            guard let row = value.object, let date = row["date"]?.string, date.utf8.count == 10,
                  date.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil,
                  let model = usageLabel(row["model"], limit: 160),
                  let tokens = row["tokens"]?.integer, tokens >= 0,
                  let cost = row["cost"]?.number, cost.isFinite, cost >= 0 else { return nil }
            return .object(["day": .string(date), "model": .string(model), "tokens": .integer(tokens), "cost": .number(cost)])
        }
        if days.count == rows.count { activity["modelDays"] = .array(days) }
        else { activity["truncated"] = .boolean(true) }
        return activity
    }
}

extension OpenClawWorkspace {
    /// OpenClaw's overview hourTokens and hourlyMessages are different metrics.
    /// Count each session at its first activity, across all pages, or omit the
    /// histogram if the source changes under us or a page is incomplete.
    func usageHours(_ first: Object, params: Object, zone: TimeZone) async throws -> JSON? {
        guard let expected = first["aggregates"]?.object?["sessionCount"]?.integer,
              let total = first["overview"]?.object?["total"]?.integer,
              (0...20_000).contains(total), (0...total).contains(expected) else { return nil }
        var page = first
        var offset = 0
        var started = 0
        var seen = Set<String>()
        var buckets = Array(repeating: 0, count: 24)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        repeat {
            try Task.checkCancellation()
            guard let rows = page["sessions"]?.array, rows.count <= 50,
                  page["overview"]?.object?["offset"] == .integer(offset),
                  page["overview"]?.object?["total"] == .integer(total),
                  page["aggregates"]?.object?["sessionCount"] == .integer(expected),
                  page["totals"] == first["totals"], page["partial"] == nil || page["partial"] == .boolean(false),
                  page["cacheStatus"]?.object?["status"] != .string("partial") else { return nil }
            for row in rows {
                guard let object = row.object, object["computing"] != .boolean(true),
                      object["agentId"] == nil || object["agentId"] == params["agentId"],
                      let usage = object["usage"]?.object,
                      let identity = object["sessionId"]?.string ?? usage["sessionId"]?.string ?? object["key"]?.string,
                      !identity.isEmpty, seen.insert(identity).inserted else { return nil }
                if let ms = usage["firstActivity"]?.number, (1...253_402_300_799_999).contains(ms) {
                    let date = Date(timeIntervalSince1970: ms / 1_000)
                    buckets[calendar.component(.hour, from: date)] += 1
                    started += 1
                } else if usage["messageCounts"]?.object?["total"]?.integer != 0 { return nil }
            }
            offset += rows.count
            if offset == total { break }
            guard !rows.isEmpty, offset < total else { return nil }
            var request = params
            request["offset"] = .integer(offset)
            guard let next = try await call("sessions.usage", request).object else { return nil }
            page = next
        } while offset < total
        guard started == expected else { return nil }
        return .array(buckets.map(JSON.integer))
    }
}
