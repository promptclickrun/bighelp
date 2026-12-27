import Foundation

// MARK: - OpenClaw catalogs and workspace browsing

extension OpenClawWorkspace {
    /// OpenClaw's skills.update writes Gateway-wide configuration. Bighelp's
    /// switches are per bot, so only expose the selected agent's read paths.
    func skills(_ profile: String, route: String, query: [String: String]) async throws -> JSON {
        let id = try await agentID(profile)
        let source = "openclaw-installed"
        if route == "/api/skills/hub/official" {
            // The Hermes editorial collection does not apply to OpenClaw.
            return .object(["skills": .array([])])
        }
        let result = try await call("skills.status", ["agentId": .string(id)]).object
        guard result?["agentId"]?.string == id else { throw WorkspaceClientError.invalidResponse }
        let rows = try Self.rows(result?["skills"])
        let groups = Dictionary(grouping: rows) { $0["name"]?.string ?? "" }
        var entries: [(skill: Object, name: String, summary: String, origin: String, enabled: Bool)] = []
        for row in rows {
            guard let name = row["name"]?.string, name.utf8.count <= 64,
                  name.range(of: "^[a-z0-9][a-z0-9._-]*$", options: .regularExpression) != nil,
                  groups[name]?.count == 1, row["blockedByAgentFilter"] != .boolean(true),
                  row["blockedByAllowlist"] != .boolean(true) else { continue }
            let origin = row["source"]?.string ?? "OpenClaw"
            let enabled = row["disabled"] != .boolean(true) && row["platformIncompatible"] != .boolean(true)
                && row["eligible"] == .boolean(true)
            let summary = row["description"]?.string ?? ""
            guard origin.utf8.count <= 32, !origin.isEmpty, !origin.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  summary.utf8.count <= 4096, !summary.contains("\0") else { continue }
            entries.append((row, name, summary, origin, enabled))
        }
        let installed: JSON = .array(entries.map { .string($0.name) })
        func item(name: String, summary: String, origin: String) -> Object {
            ["identifier": .string(name), "name": .string(name), "description": .string(summary),
             "source": .string(source), "trust_level": .string("Installed"), "tags": .array([]),
             "category": .string(origin), "installed": .boolean(true)]
        }
        switch route {
        case "/api/skills":
            // The Hub consumes the array directly. The workspace operation
            // performer wraps this same array for the bot's skills catalog.
            return .array(entries.map {
                .object(["name": .string($0.name), "description": .string($0.summary),
                    "category": .string($0.origin), "provenance": .string($0.origin), "enabled": .boolean($0.enabled)])
            })
        case "/api/skills/hub/sources":
            let local: JSON = .object(["id": .string(source), "label": .string("OpenClaw"),
                "available": .boolean(true), "searchable": .boolean(true)])
            return .object(["sources": .array([local]), "featured": .array([]), "installed": installed,
                "index_available": .boolean(true)])
        case "/api/skills/hub/search":
            guard ["all", source].contains(query["source"] ?? "all"), let term = query["q"], !term.isEmpty,
                  term.utf8.count <= 512, let limit = Int(query["limit"] ?? "50"), (1...100).contains(limit)
            else { throw WorkspaceClientError.invalidRequest }
            let matches = entries.filter {
                $0.name.localizedCaseInsensitiveContains(term) || $0.summary.localizedCaseInsensitiveContains(term)
            }
            return .object(["results": .array(matches.prefix(limit).map {
                .object(item(name: $0.name, summary: $0.summary, origin: $0.origin))
            }), "source_counts": .object([source: .integer(matches.count)]), "installed": installed, "timed_out": .array([])])
        default:
            let preview = route == "/api/skills/hub/preview"
            guard let name = query[preview ? "identifier" : "name"], let entry = entries.first(where: { $0.name == name }),
                  let path = entry.skill["filePath"]?.string, !path.isEmpty else { throw WorkspaceClientError.invalidRequest }
            // The path can only come from this agent's freshly discovered inventory.
            let file = try await call("skills.files.get", ["agentId": .string(id), "path": .string(path)]).object
            guard file?["name"] == .string(name), file?["path"]?.string?.utf8.elementsEqual(path.utf8) == true,
                  let content = file?["content"]?.string, content.utf8.count <= 256_000, !content.contains("\0") else {
                throw WorkspaceClientError.invalidResponse
            }
            if preview {
                var card = item(name: name, summary: entry.summary, origin: entry.origin)
                card["skill_md"] = .string(content)
                card["files"] = .array([.string("SKILL.md")])
                return .object(card)
            }
            return .object(["name": .string(name), "content": .string(content)])
        }
    }

    func plugins() async throws -> JSON {
        let result = try await call("plugins.list", [:])
        let entries: [JSON] = try Self.rows(result.object?["plugins"]).compactMap { row in
            guard row["installed"] == .boolean(true), let id = row["id"]?.string, let enabled = row["enabled"]?.boolean
            else { return nil }
            let state = enabled ? (row["state"] == .string("error") ? "inactive" : "enabled") : "disabled"
            var entry: Object = ["key": .string(id), "name": row["name"] ?? .string(id), "enabled": .boolean(enabled),
                "runtime_status": .string(state), "source": row["origin"] ?? .string("OpenClaw"),
                "description": row["description"] ?? .string(""), "can_remove": .boolean(false),
                "can_update_git": .boolean(false), "auth_required": .boolean(false)]
            entry["version"] = row["version"]
            return .object(entry)
        }
        return .object(["plugins": .array(entries)])
    }

    func mcpServers() async throws -> JSON {
        // Only project names and transport. URLs, command lines, env, headers and
        // the rest of config.get (including the raw document) must stay private.
        let result = try await call("config.get", [:])
        guard let config = result.object?["config"]?.object else { throw WorkspaceClientError.invalidResponse }
        let servers = config["mcp"]?.object?["servers"]?.object ?? [:]
        let rows: [JSON] = servers.keys.sorted().compactMap { name in
            guard let server = servers[name]?.object, !name.contains(where: \.isWhitespace) else { return nil }
            let transport = server["transport"]?.string ?? (server["url"] != nil ? "http" :
                (server["command"] != nil ? "stdio" : "unknown"))
            return .object(["name": .string(name), "enabled": .boolean(server["enabled"] != .boolean(false)),
                "transport": .string(transport), "args": .array([])])
        }
        return .object(["servers": .array(rows)])
    }

    func toolsets(_ profile: String) async throws -> JSON {
        let id = try await agentID(profile)
        let result = try await call("tools.catalog", ["agentId": .string(id), "includePlugins": .boolean(true)])
        guard result.object?["agentId"] == .string(id) else { throw WorkspaceClientError.invalidResponse }
        // The Gateway advertises tool groups, not a host-wide enable switch.
        // Availability in a conversation is governed by its own tool policy.
        let entries: [JSON] = try Self.rows(result.object?["groups"]).map { group in
            let ids: [JSON] = try Self.rows(group["tools"]).compactMap { $0["id"] }
            return .object(["name": .string(try Self.required(group["id"])),
                "label": .string(try Self.required(group["label"])), "tools": .array(ids),
                "platform": .string("openclaw"), "platform_label": .string("OpenClaw"),
                "description": .string("Access depends on the chat’s tool policy."),
                "enabled": .boolean(!ids.isEmpty), "configured": .boolean(!ids.isEmpty)])
        }
        return .object(["toolsets": .array(entries)])
    }

    func channels() async throws -> JSON {
        let status = try await call("channels.status", ["probe": .boolean(false)]).object
        guard let channels = status?["channels"]?.object else { throw WorkspaceClientError.invalidResponse }
        let labels = status?["channelLabels"]?.object
        let entries: [JSON] = channels.keys.sorted().compactMap { id in
            guard let channel = channels[id]?.object else { return nil }
            let accounts = status?["channelAccounts"]?.object?[id]?.array?.compactMap(\.object) ?? []
            func state(_ key: String) -> Bool {
                channel[key] == .boolean(true) || accounts.contains { $0[key] == .boolean(true) }
            }
            let running = state("running"), configured = state("configured")
            let enabled = state("enabled") || running
            let summary = running ? "running" : (configured ? "configured" : (enabled ? "enabled" : "disabled"))
            return .object(["id": .string(id), "name": labels?[id] ?? .string(id), "state": .string(summary),
                "description": .string("Managed in OpenClaw"), "configured": .boolean(configured),
                "enabled": .boolean(enabled), "gateway_running": .boolean(running), "env_vars": .array([])])
        }
        return .object(["platforms": .array(entries)])
    }

    func projects(_ method: String, _ params: Object) async throws -> JSON {
        let id = try await agentID(params["profile"]?.string ?? "default")
        let inventory = try await call("projects.list", [:])
        let available = try Self.rows(inventory.object?["projects"]).filter {
            $0["agentId"] == nil || $0["agentId"] == .string(id)
        }
        func project(_ row: Object) throws -> JSON {
            let folders: [JSON]
            if let path = row["repoRoot"]?.string {
                folders = [.object(["path": .string(path), "is_primary": .boolean(true)])]
            } else {
                folders = []
            }
            return .object(["id": .string(try Self.required(row["id"])),
                "name": .string(try Self.required(row["displayName"])),
                "archived": .boolean(false), "folders": .array(folders)])
        }
        switch method {
        case "projects.get":
            guard let row = available.first(where: { $0["id"] == params["id"] }) else {
                throw WorkspaceClientError.rejected(code: "project_not_found")
            }
            return .object(["project": try project(row)])
        case "projects.discover_repos":
            let roots = available.filter { $0["repoRoot"]?.string != nil }
            var counts: [String: Int] = [:]
            var offset = 0
            while !roots.isEmpty {
                let page = try await call("sessions.list", ["agentId": .string(id), "archived": .string("all"),
                    "limit": .integer(200), "offset": .integer(offset)]).object
                for session in try Self.rows(page?["sessions"]) where session["agentId"] == .string(id) {
                    if let project = session["projectId"]?.string { counts[project, default: 0] += 1 }
                }
                guard page?["hasMore"] == .boolean(true) else { break }
                guard let next = page?["nextOffset"]?.integer, next > offset, next < 10_000 else {
                    throw WorkspaceClientError.capacityExceeded
                }
                offset = next
            }
            let repos: [JSON] = roots.compactMap { row in
                guard let path = row["repoRoot"], let label = row["displayName"], let project = row["id"]?.string else {
                    return nil
                }
                return .object(["root": path, "label": label, "sessions": .integer(counts[project, default: 0])])
            }
            return .object(["repos": .array(repos)])
        case "projects.for_cwd":
            let path = try Self.required(params["cwd"])
            let match = available.filter { row in
                guard let root = row["repoRoot"]?.string else { return false }
                return path.utf8.elementsEqual(root.utf8) || path.utf8.starts(with: (root + "/").utf8)
            }.max { ($0["repoRoot"]?.string?.utf8.count ?? 0) < ($1["repoRoot"]?.string?.utf8.count ?? 0) }
            return .object(["cwd": .string(path), "project": try match.map(project) ?? .null])
        default: return .object(["projects": .array(try available.map(project))])
        }
    }

    func files(_ route: String, profile: String, path: String?) async throws -> JSON {
        let row = try await agent(profile)
        let root = row.row["workspace"]?.string.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/workspace"
        let current = path == nil || path == "~" || path == "" ? root : (path ?? root)
        let prefix = root == "/" ? "/" : root + "/"
        guard current.utf8.elementsEqual(root.utf8) || current.utf8.starts(with: prefix.utf8) else {
            throw WorkspaceClientError.invalidRequest
        }
        let relative = current == root ? "" : String(current.dropFirst(prefix.count))
        let parts = relative.isEmpty ? [] : relative.components(separatedBy: "/")
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") }),
              current.utf8.count <= 4096, !current.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw WorkspaceClientError.invalidRequest }

        // Send only relative paths. OpenClaw enforces its workspace boundary,
        // including symlink, hardlink, size and content restrictions.
        let params: Object = ["agentId": .string(row.id), "path": .string(relative)]
        var result: Object = ["path": .string(current), "root": .string(root), "locked_root": .string(root),
            "can_change_path": .boolean(false)]
        if route == "/api/files/read" || route == "/api/fs/read-text" {
            let response = try await call("agents.workspace.get", params).object
            guard response?["agentId"]?.string == row.id, let file = response?["file"]?.object,
                  file["path"]?.string?.utf8.elementsEqual(relative.utf8) == true,
                  let content = file["content"]?.string, let mime = file["mimeType"]?.string,
                  let size = file["size"]?.integer, let name = file["name"]?.string,
                  name == parts.last else { throw WorkspaceClientError.invalidResponse }
            if route == "/api/fs/read-text" {
                guard file["encoding"] == .string("utf8"), content.utf8.count == size, size <= 524288 else {
                    throw WorkspaceClientError.unavailable(.unsupportedOperation)
                }
                return .object(["path": .string(current), "text": .string(content), "binary": .boolean(false),
                    "truncated": .boolean(false)])
            }
            let bytes: Data
            switch file["encoding"]?.string {
            case "utf8": bytes = Data(content.utf8)
            case "base64":
                guard let data = Data(base64Encoded: content) else { throw WorkspaceClientError.invalidResponse }
                bytes = data
            default: throw WorkspaceClientError.invalidResponse
            }
            guard bytes.count == size else { throw WorkspaceClientError.invalidResponse }
            result["data_url"] = .string("data:\(mime);base64," + bytes.base64EncodedString())
            result["size"] = .integer(size)
            result["name"] = .string(name)
            result["mime_type"] = .string(mime)
            result["mtime"] = file["updatedAtMs"]?.number.map { .number($0 / 1000) }
            return .object(result)
        }
        var entries: [JSON] = []
        var seen = Set<Data>()
        while true {
            var page = params
            page["offset"] = .integer(entries.count)
            page["limit"] = .integer(500)
            let reply = try await call("agents.workspace.list", page).object
            guard reply?["agentId"] == .string(row.id), reply?["path"]?.string?.utf8.elementsEqual(relative.utf8) == true,
                  reply?["offset"]?.integer == entries.count, let total = reply?["totalEntries"]?.integer,
                  total <= 50000 else { throw WorkspaceClientError.invalidResponse }
            let rows = try Self.rows(reply?["entries"])
            guard !rows.isEmpty || entries.count == total, entries.count + rows.count <= total else {
                throw WorkspaceClientError.invalidResponse
            }
            for entry in rows {
                guard let name = entry["name"]?.string, !name.isEmpty, !name.contains("/"), !name.contains("\\"),
                      name != ".", name != "..", seen.insert(Data(name.utf8)).inserted,
                      let kind = entry["kind"]?.string, kind == "directory" || kind == "file" else {
                    throw WorkspaceClientError.invalidResponse
                }
                let child = (current == "/" ? "" : current) + "/" + name
                var projected: Object = ["name": .string(name), "path": .string(child),
                    "is_directory": .boolean(kind == "directory"), "isDirectory": .boolean(kind == "directory")]
                projected["size"] = entry["size"]
                projected["mtime"] = entry["updatedAtMs"]?.number.map { .number($0 / 1000) }
                entries.append(.object(projected))
            }
            if entries.count == total { break }
        }
        result["entries"] = .array(entries)
        if !parts.isEmpty {
            result["parent"] = .string(parts.count == 1 ? root : prefix + parts.dropLast().joined(separator: "/"))
        }
        return .object(result)
    }
}

extension OpenClawWorkspace {
    func systemStats() async throws -> JSON {
        let info = try await call("system.info", [:]).object
        let status = try await call("status", [:]).object
        guard let info, let version = status?["runtimeVersion"]?.string else {
            throw WorkspaceClientError.invalidResponse
        }
        func capacity(_ totalKey: String, _ freeKey: String, _ available: String) -> JSON? {
            guard let total = info[totalKey]?.integer, total > 0, let free = info[freeKey]?.integer,
                  (0...total).contains(free) else { return nil }
            return .object(["total": .integer(total), "used": .integer(total - free), available: .integer(free),
                "percent": .number(100 * Double(total - free) / Double(total))])
        }
        var result: Object = ["hermes_version": .string("OpenClaw " + version),
            "python_version": .string("—"), "psutil": .boolean(false)]
        result["arch"] = info["arch"]
        result["os"] = info["platform"]
        result["os_release"] = info["release"]
        result["hostname"] = info["hostname"]
        result["cpu_count"] = info["cpuCount"]
        result["load_avg"] = info["loadAverage"]
        result["uptime_seconds"] = info["hostUptimeMs"]?.integer.map { .integer($0 / 1000) }
        result["memory"] = capacity("memoryTotalBytes", "memoryFreeBytes", "available")
        result["disk"] = capacity("diskTotalBytes", "diskAvailableBytes", "free")
        return .object(result)
    }

    func memory(_ profile: String) async throws -> JSON {
        let id = try await agentID(profile)
        let params: Object = ["agentId": .string(id)]
        let status = try await call("memory.status", params).object
        let files = try await call("agents.files.list", params).object
        guard files?["agentId"] == .string(id), status?["agentId"] == .string(id),
              let provider = status?["providerId"]?.string, let state = status?["status"]?.string else {
            throw WorkspaceClientError.invalidResponse
        }
        let rows = try Self.rows(files?["files"])
        func bytes(_ name: String) throws -> JSON {
            guard let file = rows.first(where: { $0["name"]?.string == name }) else {
                throw WorkspaceClientError.invalidResponse
            }
            if file["missing"] == .boolean(true) { return .integer(0) }
            guard let count = file["size"]?.integer, count >= 0 else { throw WorkspaceClientError.invalidResponse }
            return .integer(count)
        }
        let setup: JSON = .object(["dependencies_installed": .boolean(state == "ready"),
            "pip_dependencies": .array([]), "external_dependencies": .array([]), "required_env": .array([])])
        let selected: JSON = .object(["name": .string(provider), "description": .string("Managed in OpenClaw"),
            "configured": .boolean(true), "available": .boolean(state == "ready" || state == "degraded"),
            "status": .string(state), "setup": setup])
        return .object(["active": .string(provider), "providers": .array([selected]),
            "builtin_files": .object(["memory": try bytes("MEMORY.md"), "user": try bytes("USER.md")])])
    }
}

extension OpenClawWorkspace {
    /// OpenClaw provides one host-wide tail. Keep search text on this device,
    /// and project only structured messages into Bighelp's in-memory log view.
    func logs(_ query: [String: String]) async throws -> JSON {
        let file = query["file"] ?? "agent", component = query["component"]
        let levels = ["DEBUG", "INFO", "WARNING", "ERROR", "CRITICAL"]
        let files = ["agent", "gateway", "errors", "gui", "desktop", "mcp"]
        guard files.contains(file), let limit = Int(query["lines"] ?? "100"), (1...500).contains(limit),
              let minimum = levels.firstIndex(of: query["level"] ?? "DEBUG"),
              (query["search"]?.utf8.count ?? 0) <= 200 else { throw WorkspaceClientError.invalidRequest }
        let tail = try await call("logs.tail", ["limit": .integer(500), "maxBytes": .integer(524288)])
        guard let lines = tail.object?["lines"]?.array, lines.count <= 500 else {
            throw WorkspaceClientError.invalidResponse
        }
        let result = Self.logRows(lines, minimum: minimum, file: file, component: component,
                                  search: query["search"], limit: limit)
        return .object(["file": .string(file), "lines": .array(result.map(JSON.string))])
    }

    nonisolated static func logRows(_ lines: [JSON], minimum: Int = 0, file: String = "agent",
                                   component: String? = nil, search: String? = nil, limit: Int = 5_000) -> [String] {
        let levels = ["DEBUG", "INFO", "WARNING", "ERROR", "CRITICAL"]
        let date = ISO8601DateFormatter()
        date.formatOptions.insert(.withFractionalSeconds)
        let seconds = ISO8601DateFormatter()
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.timeZone = .current
        local.dateFormat = "yyyy-MM-dd HH:mm:ss,SSS"
        let decoder = JSONDecoder()
        let aliases = ["TRACE": "DEBUG", "WARN": "WARNING", "FATAL": "CRITICAL"]
        var matches: [String] = []
        for line in lines.reversed() {
            guard let raw = line.string, raw.utf8.count <= 32768,
                  let row = try? decoder.decode(Object.self, from: Data(raw.utf8)),
                  let meta = row["_meta"]?.object,
                  let level = (meta["logLevelName"]?.string ?? row["level"]?.string)?.uppercased(),
                  let severity = levels.firstIndex(of: aliases[level] ?? level), severity >= minimum,
                  file != "errors" || severity >= 3,
                  let time = row["time"]?.string ?? meta["date"]?.string,
                  let timestamp = date.date(from: time) ?? seconds.date(from: time),
                  let message = row["message"]?.string ?? row["1"]?.string ?? row["0"]?.string,
                  !message.hasPrefix("{"), !message.contains("\0"), !message.contains("\n"),
                  !message.contains("\r"), !message.contains("-----BEGIN") else { continue }
            let name = meta["name"]?.string ?? "openclaw"
            let context = try? decoder.decode(Object.self, from: Data(name.utf8))
            let subsystem = context?["subsystem"]?.string ?? context?["module"]?.string ?? name
            let logger = subsystem.range(of: "^[a-zA-Z0-9._/-]{1,128}$", options: .regularExpression) == nil
                ? "openclaw" : subsystem
            let parts = logger.split(separator: "/").map(String.init)
            guard (file == "agent" || file == "errors" || parts.contains(file)),
                  component.map({ parts.contains($0) }) != false else { continue }
            let text = HermesLogRedactor.redact("\(local.string(from: timestamp)) \(levels[severity]) \(logger): \(message)")
            guard text.utf8.count <= 32768, search.map({ text.localizedCaseInsensitiveContains($0) }) != false
            else { continue }
            matches.append(text)
            if matches.count == limit { break }
        }
        return matches.reversed()
    }
}
