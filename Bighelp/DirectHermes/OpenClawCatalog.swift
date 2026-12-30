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
        guard let response = try await call("plugins.list", [:]).object else {
            throw WorkspaceClientError.invalidResponse
        }
        let installed = try OpenClawPlugins.entries(response).filter(\.installed)
        return .object(["plugins": .array(installed.map(\.summary))])
    }

    func mcpServers() async throws -> JSON {
        guard let response = try await call("config.get", [:]).object else {
            throw WorkspaceClientError.invalidResponse
        }
        // The chat picker accepts only identifiers without whitespace.
        // The MCP management screen can show the full set of display names.
        let entries = try OpenClawMCP.servers(response).rows.filter { !$0.name.contains(where: \.isWhitespace) }
        return .object(["source": .string("openclaw"), "servers": .array(entries.map(\.summary))])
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

    /// The folder a bot works in, from its `agents.list` row.
    static func folder(_ row: Object) -> String {
        row["workspace"]?.string.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/workspace"
    }

    /// A path in a bot's folder as the Gateway takes it: relative to that folder, and never out of it.
    static func place(_ path: String, in root: String) throws -> String {
        let prefix = root == "/" ? "/" : root + "/"
        guard path.utf8.elementsEqual(root.utf8) || path.utf8.starts(with: prefix.utf8) else {
            throw WorkspaceClientError.invalidRequest
        }
        let relative = path == root ? "" : String(path.dropFirst(prefix.count))
        let parts = relative.isEmpty ? [] : relative.components(separatedBy: "/")
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") }),
              path.utf8.count <= 4096, !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw WorkspaceClientError.invalidRequest }
        return relative
    }

    func files(_ route: String, profile: String, path: String?) async throws -> JSON {
        let row = try await agent(profile)
        let root = Self.folder(row.row)
        let current = path == nil || path == "~" || path == "" ? root : (path ?? root)
        let prefix = root == "/" ? "/" : root + "/"
        let relative = try Self.place(current, in: root)
        let parts = relative.isEmpty ? [] : relative.components(separatedBy: "/")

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

// The native Discovery contract. Data belongs to the currently connected
// Gateway and selected agent; cursors never transfer between query scopes.
enum OpenClawDiscovery {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]
    enum Kind: String, CaseIterable, Identifiable { case plugin, skill; var id: String { rawValue } }
    enum Feed: String, CaseIterable, Identifiable {
        case all, featured, trending, official
        var id: String { rawValue }
    }
    enum Status: String, CaseIterable {
        case all = "All", installed = "Installed", available = "Not installed", enabled = "Enabled", disabled = "Disabled"
    }
    static func matches(_ item: Item, status: Status, officialOnly: Bool) -> Bool {
        guard !officialOnly || item.official else { return false }
        switch status {
        case .all: return true
        case .installed: return item.installed == true
        case .available: return item.installed == false
        case .enabled: return item.installed == true && item.enabled == true
        case .disabled: return item.installed == true && item.enabled == false
        }
    }
    enum Sort: String, CaseIterable {
        case registry = "Catalog order", name = "Name", downloads = "Downloads", installs = "Installs"
    }
    static func availableSorts(_ items: [Item]) -> [Sort] {
        [.registry, .name] + (items.contains { $0.downloads != nil } ? [.downloads] : [])
            + (items.contains { $0.installs != nil } ? [.installs] : [])
    }
    static func sorted(_ items: [Item], by sort: Sort) -> [Item] {
        switch sort {
        case .registry: items
        case .name: sortedInstalled(items, by: .name, name: \.name)
        case .downloads: items.sorted { ($0.downloads ?? -1) > ($1.downloads ?? -1) }
        case .installs: items.sorted { ($0.installs ?? -1) > ($1.installs ?? -1) }
        }
    }
    static func sortedInstalled<T>(_ items: [T], by sort: Sort, name: (T) -> String) -> [T] {
        guard sort == .name else { return items }
        return items.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
    }
    struct Query: Hashable {
        let kind: Kind
        let feed: Feed
        let term: String
        let category: String?
        var categorizedSkills: Bool { kind == .skill && category != nil }
        var method: String { kind == .plugin ? "plugins.catalog.browse" : categorizedSkills ? "skills.search" : "catalog.browse" }
        func params(agent: String?, cursor: String?) throws -> Object {
            guard term.count <= 200, !term.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  category.map({ Self.validCategory($0) }) != false,
                  cursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 }) != false else { throw WorkspaceClientError.invalidRequest }
            var out: Object = [:]
            if kind == .plugin {
                out = ["intent": .string(feed.rawValue), "pageSize": .integer(40)]
                if let category { out["category"] = .string(category) }
            } else if categorizedSkills {
                // Native category search lacks local status; the detail page
                // must look up the exact agent-scoped catalog entry.
                out = ["limit": .integer(40), "category": .string(category!)]
            } else {
                guard let agent, !agent.isEmpty, feed != .featured else { throw WorkspaceClientError.invalidRequest }
                out = ["kind": .string("skill"), "agentId": .string(agent), "pageSize": .integer(40),
                       "officialOnly": .boolean(feed == .official), "feed": .string(term.isEmpty && feed == .trending ? "trending" : "catalog")]
                if !term.isEmpty && cursor != nil { throw WorkspaceClientError.invalidRequest }
            }
            if !term.isEmpty { out["query"] = .string(term) }
            if let cursor { out["cursor"] = .string(cursor) }
            return out
        }
        static func validCategory(_ value: String) -> Bool {
            value.range(of: "^[a-z][a-z0-9-]{0,63}$", options: .regularExpression) != nil
        }
    }
    struct Category: Identifiable, Hashable {
        let id: String, label: String, description: String, icon: String
        let order: Int
        var symbol: String {
            // Translate upstream's named icons, not the subject of a listing.
            ["message-circle":"bubble.left.and.bubble.right", "brain":"brain.head.profile", "bot":"person.2.wave.2",
             "database":"cylinder", "book-open":"book", "mic":"mic", "globe":"globe", "package":"shippingbox",
             "monitor":"desktopcomputer", "palette":"paintpalette", "shield":"shield", "plug":"powerplug",
             "code-xml":"chevron.left.forwardslash.chevron.right", "server":"server.rack", "files":"doc.on.doc",
             "inbox":"tray", "list-todo":"checklist", "calendar-days":"calendar", "wallet-cards":"wallet.pass",
             "megaphone":"megaphone", "chart-no-axes-combined":"chart.bar.xaxis", "workflow":"point.3.connected.trianglepath.dotted",
             "search":"magnifyingglass", "zap":"bolt", "wrench":"wrench", "settings-2":"slider.horizontal.3", "shapes":"square.on.circle"][icon] ?? "square.grid.2x2"
        }
    }
    static func categories(_ payload: Object) throws -> [Category] {
        guard let array = payload["categories"]?.array else { return [] }
        guard array.count <= 128 else { throw WorkspaceClientError.capacityExceeded }
        var seen = Set<String>()
        return try array.enumerated().map { offset, value in
            guard let row = value.object, let slug = row["slug"]?.string, Query.validCategory(slug),
                  seen.insert(slug).inserted, let label = string(row["label"], max: 256) else { throw WorkspaceClientError.invalidResponse }
            return Category(id: slug, label: label, description: string(row["description"], max: 4096) ?? "",
                            icon: string(row["icon"], max: 64) ?? "", order: row["order"]?.integer ?? offset)
        }.sorted { $0.order < $1.order }
    }
    static func string(_ value: JSON?, max: Int = 512) -> String? {
        guard let text = value?.string, !text.isEmpty, text.utf8.count <= max, !text.contains("\0") else { return nil }
        return text
    }
    struct Item: Hashable, Identifiable {
        let kind: Kind, registry: String, ref: String, name: String
        let summary: String, author: String?, package: String?, version: String?, icon: String?, image: URL?
        let categories: [String], official: Bool, verification: String?, downloads: Int?, installs: Int?
        private(set) var installed: Bool?, enabled: Bool?, eligible: Bool?, state: String?, pluginID: String?, skillKey: String?
        private(set) var installSource: String?, installID: String?
        let installOnly: Bool
        var id: String { "\(kind.rawValue):\(registry):\(ref)" }
        var status: String {
            if let state { return state == "needs-setup" ? "Needs setup" : state == "not-installed" ? "Available" : state.capitalized }
            if installed == nil { return "Check availability" }
            if installed == false { return "Available" }
            if eligible == false { return "Not eligible" }
            return enabled == true ? "Enabled" : "Installed"
        }
        var installable: Bool { installed == false && !installOnly && (kind == .skill || installSource != nil) }
        func reconciled(with entry: OpenClawPlugins.Entry) -> Item? {
            guard kind == .plugin, entry.catalogID == ref || (entry.catalogID == nil && entry.package == package && package != nil)
            else { return nil }
            var result = self
            result.installed = entry.installed
            result.enabled = entry.enabled
            result.state = entry.failed ? "error" : entry.installed ? (entry.enabled ? "enabled" : "disabled") : "not-installed"
            result.pluginID = entry.id
            if entry.installed { result.installSource = nil; result.installID = nil }
            return result
        }

        /// A catalog listing is identified by its registry, ID, publisher
        /// and package, not by its mutable local action or installed ID.
        func sameListing(as other: Item) -> Bool {
            id == other.id && package == other.package && author == other.author && official == other.official
        }
        init(_ row: Object, query: Query, agent: String?) throws {
            kind = query.kind
            if query.categorizedSkills {
                guard let ref = string(row["installRef"]), let registry = string(row["registry"]), let name = string(row["displayName"]) else {
                    throw WorkspaceClientError.invalidResponse
                }
                self.ref = ref; self.registry = registry; self.name = name
                summary = string(row["summary"], max: 4096) ?? ""; author = string(row["ownerHandle"])
                package = nil; version = string(row["version"]); icon = string(row["icon"]); image = nil
                categories = (row["categories"]?.array ?? []).compactMap(\.string).filter(Query.validCategory)
                official = row["official"] == .boolean(true); verification = string(row["trustState"]); downloads = nil; installs = nil
                installed = nil; enabled = nil; eligible = nil; state = nil; pluginID = nil; skillKey = nil; installSource = nil
                installID = nil; installOnly = row["installOnly"] == .boolean(true)
                return
            }
            guard let ref = string(row["id"]), let catalog = row["catalog"]?.object,
                  let local = row["local"]?.object, let name = string(catalog["name"]),
                  let installed = local["installed"]?.boolean, let enabled = local["enabled"]?.boolean,
                  let official = catalog["official"]?.boolean, let categoryValues = catalog["categories"]?.array,
                  categoryValues.count <= 128 else { throw WorkspaceClientError.invalidResponse }
            if kind == .skill {
                guard row["kind"] == .string("skill"), row["installRef"] == .string(ref),
                      string(row["registry"]) != nil, let agent, local["agentId"] == .string(agent),
                      local["eligible"]?.boolean != nil else { throw WorkspaceClientError.invalidResponse }
            }
            self.ref = ref; registry = string(row["registry"]) ?? "clawhub"; self.name = name
            self.installed = installed; self.enabled = enabled; self.official = official
            eligible = local["eligible"]?.boolean; state = string(local["state"]); pluginID = string(local["pluginId"])
            skillKey = string(local["skillKey"])
            summary = string(catalog["summary"], max: 4096) ?? ""; author = string(catalog["author"])
            package = string(catalog["packageName"]); version = string(catalog["latestVersion"])
            icon = string(catalog["icon"]); verification = string(catalog["verificationTier"]) ?? string(row["trustState"])
            downloads = catalog["downloads"]?.integer; installs = catalog["installs"]?.integer
            categories = categoryValues.compactMap(\.string).filter(Query.validCategory)
            let imageURL = string(catalog["imageUrl"], max: 2048).flatMap(URL.init(string:))
            // Only registry-served icons are fetched; no arbitrary community URLs.
            image = official && imageURL?.scheme == "https" && imageURL?.host == "clawhub.ai"
                && imageURL?.user == nil && imageURL?.password == nil && imageURL?.port == nil
                && imageURL?.path.hasPrefix("/api/v1/skill-icons/") == true ? imageURL : nil
            let action = local["action"]?.string, install = local["install"]?.object
            let source = install?["source"]?.string
            if kind == .plugin, action == "install", !installed,
               source == "official", official, let pluginID, install?["pluginId"] == .string(pluginID) {
                installSource = source; installID = pluginID
            } else if kind == .plugin, action == "install", !installed,
                      source == "clawhub", let package, install?["packageName"] == .string(package) {
                installSource = source; installID = package
            } else { installSource = nil; installID = nil }
            installOnly = row["installOnly"] == .boolean(true)
        }
    }
    struct Page {
        let items: [Item], categories: [Category], cursor: String?, remoteError: Bool
        init(_ payload: Object, query: Query, agent: String?) throws {
            guard let rows = payload[query.categorizedSkills ? "results" : "items"]?.array, rows.count <= 500 else { throw WorkspaceClientError.invalidResponse }
            if query.kind == .skill && !query.categorizedSkills {
                let expected = !query.term.isEmpty ? "search" : query.feed == .trending ? "trending" : "catalog"
                guard payload["mode"] == .string(expected) else { throw WorkspaceClientError.invalidResponse }
            }
            var seen = Set<String>()
            items = try rows.map { value in
                guard let row = value.object else { throw WorkspaceClientError.invalidResponse }
                return try Item(row, query: query, agent: agent)
            }.filter { seen.insert($0.id).inserted }
            categories = try OpenClawDiscovery.categories(payload)
            cursor = string(payload["nextCursor"], max: 4096)
            remoteError = payload["remoteError"].map { $0 != .null } == true
        }
    }
}

extension OpenClawDiscovery {
    struct Detail: Equatable {
        let item: Item
        let version: String?
        let source: String
        let securityStatus: String?
        let securitySummary: String?
        let scanVerdict: String?
        let downloadability: String?
        let card: String?
        let remoteError: Bool
        let canInstall: Bool
        let integrity: String?
        let requirements: [String]

        func matchesReview(_ prior: Detail) -> Bool {
            item.sameListing(as: prior.item)
                && item.installID == prior.item.installID && item.installSource == prior.item.installSource
                && item.installed == prior.item.installed && version == prior.version && source == prior.source
                && scanVerdict == prior.scanVerdict && securityStatus == prior.securityStatus
                && securitySummary == prior.securitySummary && card == prior.card
                && requirements == prior.requirements && integrity == prior.integrity
                && downloadability == prior.downloadability && canInstall && prior.canInstall
        }

        init(item: Item, payload: Object) throws {
            self.item = item
            let detail = item.kind == .plugin ? payload["detail"]?.object ?? [:] : payload
            if item.kind == .plugin {
                guard payload["plugin"]?.object?["id"] == .string(item.ref),
                      let current = payload["plugin"]?.object,
                      try Item(current, query: .init(kind: .plugin, feed: .all, term: "", category: nil), agent: nil).sameListing(as: item),
                      (detail["packageName"]?.string).map({ $0 == item.package }) != false
                else { throw WorkspaceClientError.conflict }
            } else {
                guard payload["installRef"] == .string(item.ref) else { throw WorkspaceClientError.invalidResponse }
            }
            version = string(detail["selectedRelease"]?.object?["version"], max: 128)
            source = string(detail["origin"]) ?? string(detail["source"]) ?? item.registry
            let security = detail["security"]?.object, moderation = detail["moderation"]?.object
            securityStatus = string(security?["scanStatus"]) ?? string(security?["status"])
            securitySummary = string(security?["summary"], max: 8000) ?? string(moderation?["summary"], max: 8000)
            scanVerdict = string(security?["verdict"]) ?? string(moderation?["verdict"])
            downloadability = string(detail["downloadability"]?.object?["status"])
            card = item.kind == .plugin ? string(detail["readme"], max: 128_000) : string(detail["card"]?.object?["content"], max: 128_000)
            remoteError = payload["remoteError"].map { $0 != .null } == true || detail["remoteError"].map { $0 != .null } == true
            integrity = string(detail["verification"]?.object?["integrity"], max: 512)
            let metadata = item.kind == .plugin ? detail["configuration"]?.array : detail["requirements"]?.object?["setup"]?.array
            requirements = (metadata ?? []).prefix(100).compactMap { value in
                guard let row = value.object, row["required"] == .boolean(true) else { return nil }
                return string(row["name"] ?? row["key"], max: 256)
            }
            // Never override an install-policy warning or unscanned third-party
            // listing. Gateway still performs the authoritative install scan.
            let blocked = ["blocked", "malicious", "suspicious", "unsafe"]
            let prohibited = moderation?["isSuspicious"] == .boolean(true) || moderation?["isMalwareBlocked"] == .boolean(true)
                || [securityStatus, scanVerdict, string(security?["status"])].compactMap { $0 }.contains(where: blocked.contains)
            let safeVersion = version.flatMap { v in v.range(of: "^[0-9A-Za-z][0-9A-Za-z.+_-]{0,127}$", options: .regularExpression) != nil ? v : nil }
            canInstall = item.installable && !remoteError && !prohibited && safeVersion != nil &&
                (item.version == nil || version == item.version) &&
                downloadability != "unavailable" &&
                (item.kind == .plugin ? item.official && ["official", "clawhub"].contains(item.installSource ?? "") &&
                    detail["packageName"]?.string == item.package && item.package != nil &&
                    securityStatus == "clean" && (scanVerdict == nil || scanVerdict == "benign") :
                    security?["status"] == .string("available") && security?["hasScanResult"] == .boolean(true) &&
                    security?["scanStatus"] == .string("clean") && ["clawhub", "https://clawhub.ai"].contains(item.registry))
        }
    }
    struct LocalSkill: Identifiable, Equatable {
        let id: String, name: String, summary: String, origin: String
        let eligible: Bool, disabled: Bool, blocked: Bool
        var status: String { blocked ? "Restricted" : disabled ? "Disabled" : eligible ? "Available to bot" : "Needs setup" }
    }
    struct ToolGroup: Identifiable, Equatable {
        struct Tool: Identifiable, Equatable { let id: String, name: String, summary: String }
        let id: String, label: String, tools: [Tool]
    }
}

extension OpenClawAdministration {
    func discoveryPage(_ query: OpenClawDiscovery.Query, cursor: String?) async throws -> OpenClawDiscovery.Page {
        let agent = query.kind == .skill ? try await agentID() : nil
        let opening = try query.params(agent: agent, cursor: cursor)
        let payload = try await request(query.method, opening)
        if let agent, try await agentID() != agent { throw WorkspaceClientError.ownerChanged }
        return try .init(payload, query: query, agent: agent)
    }

    func discoverySkillCategories() async throws -> [OpenClawDiscovery.Category] {
        try OpenClawDiscovery.categories(await request("skills.categories", [:]))
    }

    func discoveryDetail(_ selection: OpenClawDiscovery.Item) async throws -> OpenClawDiscovery.Detail {
        var item = selection
        if item.kind == .skill {
            // Browse/category rows are snapshots. Resolve the exact publisher-
            // qualified listing and its current installed state for this bot.
            let query = OpenClawDiscovery.Query(kind: .skill, feed: .all, term: item.name.prefix(200).description, category: nil)
            let page = try await discoveryPage(query, cursor: nil)
            guard let matching = page.items.first(where: { $0.id == item.id }), !page.remoteError else {
                throw WorkspaceClientError.unavailable(.unsupportedOperation)
            }
            item = matching
        }
        guard !item.installOnly else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        var params: Object = [item.kind == .plugin ? "id" : "slug": .string(item.ref)]
        if let version = item.version { params["version"] = .string(version) }
        let reply = try await request(item.kind == .plugin ? "plugins.catalog.get" : "skills.detail", params)
        // Browse summaries can differ from detail (e.g. a newer download
        // count); preserve security identity and current local state only.
        if item.kind == .plugin, let current = reply["plugin"]?.object {
            let fresh = try OpenClawDiscovery.Item(current, query: .init(kind: .plugin, feed: .all, term: "", category: nil), agent: nil)
            guard fresh.sameListing(as: item) else { throw WorkspaceClientError.conflict }
            item = fresh
        }
        return try .init(item: item, payload: reply)
    }

    func discoveryInstalledSkills() async throws -> [OpenClawDiscovery.LocalSkill] {
        let agent = try await agentID()
        let payload = try await request("skills.status", ["agentId": .string(agent)])
        guard payload["agentId"] == .string(agent) else { throw WorkspaceClientError.invalidResponse }
        let rows = try OpenClawWorkspace.rows(payload["skills"])
        guard rows.count <= 4096 else { throw WorkspaceClientError.capacityExceeded }
        var seen = Set<String>()
        return rows.compactMap { row in
            guard let id = OpenClawDiscovery.string(row["skillKey"]), seen.insert(id).inserted,
                  let name = OpenClawDiscovery.string(row["name"]) else { return nil }
            return .init(id: id, name: name, summary: OpenClawDiscovery.string(row["description"], max: 4096) ?? "",
                         origin: OpenClawDiscovery.string(row["source"]) ?? "",
                         eligible: row["eligible"] == .boolean(true), disabled: row["disabled"] == .boolean(true),
                         blocked: row["blockedByAgentFilter"] == .boolean(true) || row["blockedByAllowlist"] == .boolean(true))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func discoveryTools() async throws -> [OpenClawDiscovery.ToolGroup] {
        let agent = try await agentID()
        let payload = try await request("tools.catalog", ["agentId": .string(agent), "includePlugins": .boolean(true)])
        guard payload["agentId"] == .string(agent) else { throw WorkspaceClientError.invalidResponse }
        let groups = try OpenClawWorkspace.rows(payload["groups"])
        guard groups.count <= 256 else { throw WorkspaceClientError.capacityExceeded }
        return try groups.map { group in
            guard let id = OpenClawDiscovery.string(group["id"]), let label = OpenClawDiscovery.string(group["label"]) else {
                throw WorkspaceClientError.invalidResponse
            }
            let tools = try OpenClawWorkspace.rows(group["tools"])
            guard tools.count <= 4096 else { throw WorkspaceClientError.capacityExceeded }
            return .init(id: id, label: label, tools: tools.compactMap { row in
                guard let id = OpenClawDiscovery.string(row["id"]) else { return nil }
                return .init(id: id, name: OpenClawDiscovery.string(row["label"]) ?? id,
                             summary: OpenClawDiscovery.string(row["description"], max: 4096) ?? "")
            })
        }
    }

    @discardableResult
    func installDiscoverySkill(_ reviewed: OpenClawDiscovery.Detail) async throws -> OpenClawDiscovery.Item {
        guard secureTransport, gateway.scopes.contains("operator.admin"), gateway.methods.contains("skills.install"),
              reviewed.item.kind == .skill, reviewed.canInstall, let version = reviewed.version else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        let agent = try await agentID()
        let fresh = try await discoveryDetail(reviewed.item)
        guard fresh.matchesReview(reviewed), fresh.item.installed == false, try await agentID() == agent else { throw WorkspaceClientError.conflict }
        // Install precisely the reviewed source, version and target workspace.
        // No global skill updates or force overwrite.
        let receipt = try await request("skills.install", ["source": .string("clawhub"),
            "slug": .string(reviewed.item.ref), "version": .string(version), "agentId": .string(agent),
            "force": .boolean(false), "timeoutMs": .integer(180_000)], mutation: true)
        guard receipt["ok"] == .boolean(true), try await agentID() == agent else { throw WorkspaceClientError.outcomeUnknown }
        let query = OpenClawDiscovery.Query(kind: .skill, feed: .all, term: reviewed.item.name.prefix(200).description, category: nil)
        let page = try await discoveryPage(query, cursor: nil)
        guard let installed = page.items.first(where: { $0.sameListing(as: reviewed.item) && $0.installed == true }),
              !page.remoteError else { throw WorkspaceClientError.outcomeUnknown }
        return installed
    }

    struct DiscoveryPluginInstallation {
        let entry: OpenClawPlugins.Entry
        let inventory: OpenClawPlugins.Inventory
        let restartRequired: Bool
    }

    /// The official catalog ID is stable, even when an install suggestion's ID
    /// (e.g. @obsidian/obsidian) becomes the manifest ID (obsidian).
    func prepareDiscoveryPlugin(_ reviewed: OpenClawDiscovery.Detail) async throws -> DiscoveryPluginInstallation {
        guard secureTransport, reviewed.item.kind == .plugin, reviewed.canInstall,
              let package = reviewed.item.package, let version = reviewed.version,
              gateway.methods.isSuperset(of: ["plugins.install", "plugins.setEnabled", "plugins.list"]) else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        let fresh = try await discoveryDetail(reviewed.item)
        guard fresh.matchesReview(reviewed) else { throw WorkspaceClientError.conflict }
        if reviewed.source != "clawhub" {
            guard reviewed.item.installSource == "official", let id = reviewed.item.installID else {
                throw WorkspaceClientError.unavailable(.unsupportedOperation)
            }
            let inventory = try await pluginInventory()
            guard let target = inventory.entries.first(where: { $0.id == id && $0.package == package && $0.officialInstall &&
                $0.version == version }), !target.installed else { throw WorkspaceClientError.conflict }
            let restart = try await prepareOfficialCatalogPlugin(target, from: inventory)
            let final = try await pluginInventory()
            guard let entry = final.entries.first(where: { $0.id == target.id && $0.version == version && $0.installed && $0.enabled }) else {
                throw WorkspaceClientError.outcomeUnknown
            }
            return .init(entry: entry, inventory: final, restartRequired: restart)
        }
        guard ["clawhub", "https://clawhub.ai"].contains(reviewed.item.registry) else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        try begin(.configEdit)
        defer { end() }

        func policyAllows(_ ids: [String]) async throws {
            let configuration = try await request("config.get", [:])
            guard configuration["valid"] == .boolean(true), let source = configuration["sourceConfig"]?.object else {
                throw WorkspaceClientError.invalidResponse
            }
            guard source["plugins"] == nil || source["plugins"]?.object != nil else { throw WorkspaceClientError.invalidResponse }
            let policy = source["plugins"]?.object ?? [:]
            guard policy["deny"] == nil || policy["deny"]?.array?.allSatisfy({ $0.string != nil }) == true else {
                throw WorkspaceClientError.invalidResponse
            }
            if policy["enabled"] == .boolean(false) || (policy["deny"]?.array ?? []).contains(where: { entry in
                ids.contains(entry.string ?? "")
            }) { throw WorkspaceClientError.unavailable(.policyRestricted) }
        }

        func installedEntry(in inventory: OpenClawPlugins.Inventory, id: String? = nil) -> OpenClawPlugins.Entry? {
            inventory.entries.first { row in
                row.installed && row.version == version && (id == nil || row.id == id) &&
                    (row.catalogID == reviewed.item.ref || (row.catalogID == nil && row.package == package))
            }
        }

        guard package.range(of: "^(?:@[a-z0-9][a-z0-9._-]*/)?[a-z0-9][a-z0-9._-]*$", options: .regularExpression) != nil
        else { throw WorkspaceClientError.invalidRequest }
        let initial = try await pluginInventory()
        guard initial.canChange, !initial.entries.contains(where: { row in
            row.installed && (row.catalogID == reviewed.item.ref || row.package == package ||
                                row.id == reviewed.item.pluginID)
        }) else { throw WorkspaceClientError.conflict }
        try await policyAllows([package, reviewed.item.pluginID].compactMap { $0 })
        // The exact reviewed registry package/version is authoritative. The
        // Gateway verifies compatibility and integrity and refuses unsafe
        // consent/policy requirements; never auto-acknowledge them here.
        var params: Object = ["source": .string("clawhub"), "packageName": .string(package),
                              "version": .string(version), "enable": .boolean(false)]
        if let integrity = reviewed.integrity { params["expectedIntegrity"] = .string(integrity) }
        let receipt = try await request("plugins.install", params, mutation: true)
        guard receipt["ok"] == .boolean(true), let id = receipt["plugin"]?.object?["id"]?.string,
              !id.isEmpty, id.utf8.count <= 256,
              receipt["plugin"]?.object?["enabled"] == .boolean(false) else {
            throw WorkspaceClientError.outcomeUnknown
        }
        var restart = receipt["restartRequired"] == .boolean(true)
        let staged = try await pluginInventory()
        guard staged.canChange, let target = installedEntry(in: staged, id: id), !target.enabled else {
            throw WorkspaceClientError.outcomeUnknown
        }
        try await policyAllows([package, target.id, reviewed.item.pluginID].compactMap { $0 })
        let activation = try await request("plugins.setEnabled", ["pluginId": .string(target.id), "enabled": .boolean(true)], mutation: true)
        guard activation["ok"] == .boolean(true), activation["plugin"]?.object?["id"] == .string(target.id),
              activation["plugin"]?.object?["enabled"] == .boolean(true) else { throw WorkspaceClientError.outcomeUnknown }
        restart = restart || activation["restartRequired"] == .boolean(true)
        let final = try await pluginInventory()
        guard let installed = installedEntry(in: final, id: target.id), installed.enabled else {
            throw WorkspaceClientError.outcomeUnknown
        }
        gateway.invalidateModelCatalog()
        return .init(entry: installed, inventory: final, restartRequired: restart)
    }
}
