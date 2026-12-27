import Foundation

// MARK: - OpenClaw models and usage

extension OpenClawWorkspace {
    private func models(_ row: Agent, session: JSON? = nil, refresh: Bool = false, configured: Bool = true) async throws -> [Object] {
        var request: Object = ["agentId": .string(row.id), "includeDetails": .boolean(true),
            "view": .string(configured ? "configured" : "default")]
        if refresh { request["refresh"] = .boolean(true) }
        if let session { request["sessionKey"] = session }
        let catalog = try await call("models.list", request)
        return try Self.rows(catalog.object?["models"])
    }

    private static func providerCatalog(_ rows: [Object], current: String) -> [JSON] {
        var slugs: [String] = []
        var providers: [String: [Object]] = [:]
        for row in rows {
            guard let slug = row["provider"]?.string, !slug.isEmpty, slug.utf8.count <= 128,
                  let id = row["id"]?.string, !id.isEmpty, id.utf8.count <= 256 else { continue }
            if providers[slug] == nil { slugs.append(slug) }
            providers[slug, default: []].append(row)
        }
        return slugs.map { slug in
            let entries = providers[slug] ?? []
            var seen = Set<String>()
            var unavailable: [JSON] = []
            var capabilities: Object = [:]
            let ids: [JSON] = entries.compactMap { model in
                guard let id = model["id"]?.string, seen.insert(id).inserted else { return nil }
                if model["manualSelectionAllowed"] == .boolean(false) || model["available"] == .boolean(false) {
                    unavailable.append(.string(id))
                }
                if let fast = model["supportsFastMode"]?.boolean {
                    capabilities[id] = .object(["fast": .boolean(fast)])
                }
                return .string(id)
            }
            return .object(["slug": .string(slug), "name": entries.first?["providerName"] ?? .string(slug),
                "models": .array(ids), "total_models": .integer(ids.count), "is_current": .boolean(current == slug),
                "unavailable_models": .array(unavailable), "capabilities": .object(capabilities)])
        }
    }

    private static func effort(_ row: Agent) -> String {
        let value = row.row["thinkingDefault"]?.string ?? ""
        return value == "off" ? "none" : value
    }

    func modelRPC(_ method: String, _ params: Object) async throws -> JSON? {
        if method == "config.get", params["session_id"] != nil { return nil }
        let row = try await agent(params["profile"]?.string ?? "default")
        let provider = params["provider"]?.string ?? row.model.provider
        let model = params["model"]?.string ?? row.model.id
        switch method {
        case "model.options":
            let catalog = try await models(row, session: params["sessionKey"], refresh: params["refresh"] == .boolean(true),
                configured: params["include_unconfigured"] != .boolean(true))
            return .object(["model": .string(model), "provider": .string(provider),
                "providers": .array(Self.providerCatalog(catalog, current: provider))])
        case "config.get":
            let key = try Self.required(params["key"])
            let value: String
            switch key {
            case "model": value = model
            case "reasoning": value = Self.effort(row)
            default: return nil
            }
            return .object(["key": .string(key), "value": .string(value), "scope": .string("global")])
        case "setup.status", "setup.runtime_check":
            let choices = try await models(row)
            guard let choice = choices.first(where: { $0["provider"]?.string == provider && $0["id"]?.string == model }),
                  let ready = choice["available"]?.boolean else { return nil }
            return .object(["provider": .string(provider), "inference_provider": .string(provider),
                "profile": .string(row.profile), "model": .string(model), "ready": .boolean(ready),
                "source": .string("OpenClaw"), "ok": .boolean(method == "setup.status" || ready)])
        default: return nil
        }
    }

    func modelHTTP(_ request: DirectHermesHTTPRequest, profile: String, query: [String: String]) async throws -> JSON? {
        if request.path == "/api/model/options" {
            return try await modelRPC("model.options", ["profile": .string(profile),
                "refresh": .boolean(query["refresh"] == "true"),
                "include_unconfigured": .boolean(query["include_unconfigured"] == "true")])
        }
        let row = try await agent(profile)
        switch request.path {
        case "/api/config":
            return .object(["agent": .object(["reasoning_effort": .string(Self.effort(row))])])
        case "/api/model/info":
            let choices = try await models(row)
            guard let choice = choices.first(where: {
                $0["provider"]?.string == row.model.provider && $0["id"]?.string == row.model.id
            }) else { return nil }
            let context = choice["contextWindow"] ?? choice["contextTokens"] ?? .integer(0)
            var caps: Object = ["context_window": context]
            caps["supports_tools"] = choice["supportsTools"]
            caps["supports_reasoning"] = choice["reasoning"]
            if let inputs = choice["input"]?.array { caps["supports_vision"] = .boolean(inputs.contains(.string("image"))) }
            return .object(["provider": .string(row.model.provider), "model": .string(row.model.id),
                "auto_context_length": context, "config_context_length": .integer(0),
                "effective_context_length": choice["contextTokens"] ?? context, "capabilities": .object(caps)])
        case "/api/model/recommended-default":
            guard let provider = query["provider"],
                  let match = try await models(row).first(where: {
                      $0["provider"]?.string == provider && $0["recommended"] == .boolean(true) &&
                        $0["manualSelectionAllowed"] != .boolean(false) && $0["available"] != .boolean(false)
                  }), let id = match["id"]?.string else { return nil }
            return .object(["provider": .string(provider), "model": .string(id)])
        case "/api/model/set":
            guard let params = request.body, params["scope"] == .string("main"),
                  params["api_key"]?.string?.isEmpty != false, params["base_url"]?.string?.isEmpty != false,
                  params["reasoning_effort"] == nil else { return nil }
            return try await chooseModel(row, params: params)
        default: return nil
        }
    }

    func chooseModel(_ row: Agent, params: Object) async throws -> JSON {
        let provider = try Self.required(params["provider"]), id = try Self.required(params["model"])
        guard !provider.contains("/"), let choice = try await models(row).first(where: {
            $0["provider"]?.string == provider && $0["id"]?.string == id
        }), choice["manualSelectionAllowed"] != .boolean(false), choice["available"] != .boolean(false) else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        if choice["local"] != .boolean(true), params["confirm_expensive_model"] != .boolean(true) {
            return .object(["confirm_required": .boolean(true),
                "confirm_message": .string("New chats will use this provider and may incur charges.")])
        }
        let result = try await call("agents.update", ["agentId": .string(row.id), "model": .string(provider + "/" + id)])
        guard result.object?["ok"] == .boolean(true), result.object?["agentId"]?.string == row.id,
              let changed = try await roster(refresh: true).first(where: { $0.id == row.id }),
              changed.model.provider == provider, changed.model.id == id else { throw WorkspaceClientError.outcomeUnknown }
        return .object(["ok": .boolean(true)])
    }

    func usage(_ profile: String, days: Int?) async throws -> JSON {
        guard let days, (1...3650).contains(days) else { throw WorkspaceClientError.invalidRequest }
        let now = Date()
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        day.timeZone = TimeZone(secondsFromGMT: 0)
        let id = try await agentID(profile)
        let report = try await call("sessions.usage", ["agentId": .string(id),
            "startDate": .string(day.string(from: now.addingTimeInterval(-86400 * Double(days - 1)))),
            "endDate": .string(day.string(from: now))]).object
        guard let totals = report?["totals"]?.object, let aggregates = report?["aggregates"]?.object,
              report?["partial"] != .boolean(true), report?["cacheStatus"]?.object?["status"] != .string("partial") else {
            throw WorkspaceClientError.transportUnavailable
        }
        // Attribute mixed-provider sessions by the Gateway's per-model totals.
        func counts(_ data: Object) -> Object {
            var row: Object = [:]
            row["input_tokens"] = data["input"]
            row["output_tokens"] = data["output"]
            row["cache_read_tokens"] = data["cacheRead"]
            if data["missingCostEntries"]?.integer == 0 { row["estimated_cost"] = data["totalCost"] }
            return row
        }
        let breakdown: [JSON] = try Self.rows(aggregates["byModel"]).compactMap { item in
            guard let model = item["model"]?.string, let provider = item["provider"]?.string,
                  let costs = item["totals"]?.object else { return nil }
            var row = counts(costs)
            row["model"] = .string(model)
            row["provider"] = .string(provider)
            row["api_calls"] = item["count"]
            return .object(row)
        }
        let daily: [JSON] = try Self.rows(aggregates["costDaily"]).compactMap { item in
            guard let date = item["date"]?.string else { return nil }
            var row = counts(item)
            row["day"] = .string(date)
            return .object(row)
        }
        var summary: Object = ["distinct_models": .integer(breakdown.count)]
        summary["total_sessions"] = aggregates["sessionCount"]
        summary["total_input"] = totals["input"]
        summary["total_output"] = totals["output"]
        summary["total_cache_read"] = totals["cacheRead"]
        summary["total_estimated_cost"] = counts(totals)["estimated_cost"]
        return .object(["daily": .array(daily), "period_days": .integer(days), "models": .array(breakdown),
            "by_model": .array(breakdown), "totals": .object(summary)])
    }
}
