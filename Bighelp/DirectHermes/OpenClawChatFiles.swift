import Foundation

/// A chat's Files and the Markdown viewer ask Hermes' `/api/fs/*` with a full path and the bot, never
/// the chat. On OpenClaw a chat that works in a project folder has that folder as its session root,
/// which the bot's own workspace listing never reaches, and only a chat can save a file. So a path
/// inside a listed chat's folder is read and saved through that chat (`sessions.files.*`), with a
/// path relative to its root. Every other read stays with the bot's workspace routes.
extension OpenClawGateway {
    /// Nil leaves the request to the routes that were there before.
    func chatFiles(_ request: DirectHermesHTTPRequest) async throws -> JSON? {
        let route = request.path
        guard ["/api/fs/default-cwd", "/api/fs/list", "/api/fs/read-text", "/api/fs/read-data-url",
               "/api/fs/write-text"].contains(route) else { return nil }
        let profile = request.query.first { $0.name == "profile" }?.value ?? "default"
        let agent = try await workspace.agent(profile)
        let home = agent.row["workspace"]?.string.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/workspace"
        if route == "/api/fs/default-cwd" { return .object(["cwd": .string(home)]) }
        let saving = route == "/api/fs/write-text"
        guard request.method == (saving ? .post : .get),
              let path = saving ? request.body?["path"]?.string : request.query.first(where: { $0.name == "path" })?.value
        else { throw WorkspaceClientError.invalidRequest }

        // A chat whose row names no folder works in the bot's workspace. The deepest folder wins,
        // and of two chats in it, the one that is open.
        func folder(_ chat: OpenClawSession) -> String { chat.summary["cwd"]?.string ?? home }
        func holds(_ root: String) -> Bool { path == root || path.utf8.starts(with: (root == "/" ? "/" : root + "/").utf8) }
        let chat = sessions.values.filter { $0.profile == profile && keyIndex[$0.key] == $0.id && holds(folder($0)) }
            .max { lhs, rhs in
                let (near, far) = (folder(lhs).utf8.count, folder(rhs).utf8.count)
                return near == far ? !lhs.attached && rhs.attached : near < far
            }
        guard let chat else {
            if saving { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
            return try await workspacePicture(route, profile: profile, path: path)
        }
        let root = folder(chat)
        // The bot's own workspace keeps its paged, read-only routes. Saving needs a chat.
        if root == home, !saving { return try await workspacePicture(route, profile: profile, path: path) }
        let relative = path == root ? "" : String(path.dropFirst(root == "/" ? 1 : root.count + 1))
        guard path.utf8.count <= 4_096, !path.contains("\\"),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              relative.isEmpty || relative.components(separatedBy: "/").allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { throw WorkspaceClientError.invalidRequest }
        var params: Object = ["sessionKey": .string(chat.key), "agentId": .string(agent.id), "path": .string(relative)]

        if route == "/api/fs/list" {
            let reply = try await call("sessions.files.list", params).object
            guard reply?["sessionKey"] == .string(chat.key), reply?["root"] == .string(root) else {
                throw WorkspaceClientError.invalidResponse
            }
            // The Gateway answers a folder that is not there with no listing at all.
            guard let listing = reply?["browser"]?.object, listing["path"] == .string(relative) else {
                throw WorkspaceClientError.rejected(code: "ENOENT")
            }
            let entries = try OpenClawWorkspace.rows(listing["entries"]).map { entry -> JSON in
                guard let name = entry["name"]?.string, !name.isEmpty, !name.contains("/"), name != ".", name != "..",
                      entry["path"] == .string(relative.isEmpty ? name : relative + "/" + name),
                      let kind = entry["kind"]?.string, kind == "directory" || kind == "file" else {
                    throw WorkspaceClientError.invalidResponse
                }
                var row: Object = ["name": .string(name), "path": .string((path == "/" ? "" : path) + "/" + name),
                    "is_directory": .boolean(kind == "directory"), "isDirectory": .boolean(kind == "directory")]
                row["size"] = entry["size"]
                row["mtime"] = entry["updatedAtMs"]?.number.map { .number($0 / 1000) }
                return .object(row)
            }
            return .object(["path": .string(path), "root": .string(root), "entries": .array(entries)])
        }

        guard !relative.isEmpty else { throw WorkspaceClientError.invalidRequest }
        let reply = try await call("sessions.files.get", params).object
        guard reply?["sessionKey"] == .string(chat.key), reply?["root"] == .string(root),
              let file = reply?["file"]?.object, file["path"] == .string(relative),
              let content = file["content"]?.string, let encoding = file["contentEncoding"]?.string,
              encoding == "utf8" || encoding == "base64" else { throw WorkspaceClientError.invalidResponse }
        switch route {
        case "/api/fs/read-text":
            // Hermes sends the first 512 KB of a longer file, marked so it opens read-only.
            let whole = content.utf8.count <= 524_288
            return .object(["path": .string(path), "binary": .boolean(encoding != "utf8"), "truncated": .boolean(!whole),
                "text": .string(encoding != "utf8" ? "" : whole ? content
                    : String(decoding: content.utf8.prefix(524_288), as: UTF8.self))])
        case "/api/fs/read-data-url":
            let type = file["mimeType"]?.string ?? "application/octet-stream"
            let bytes = encoding == "base64" ? content : Data(content.utf8).base64EncodedString()
            return .object(["dataUrl": .string("data:\(type);base64," + bytes)])
        default:
            // Hermes replaces the file as it is now. The hash just read makes that one step here too.
            guard let text = request.body?["content"]?.string, encoding == "utf8", let hash = file["hash"]?.string else {
                throw WorkspaceClientError.unavailable(.unsupportedOperation)
            }
            params["content"] = .string(text)
            params["expectedHash"] = .string(hash)
            let saved: Object?
            do {
                saved = try await call("sessions.files.set", params).object
            } catch DirectHermesError.rpcRejected(code: 4030, _) {
                // The Gateway saves a file only for an admin pairing. Say so in plain words.
                throw DirectHermesError.rpcRejected(code: 4030, message: HermesRefusalMessage(
                    "Saving a file needs this computer added with Manage this Gateway on", openClaw: true))
            }
            guard saved?["sessionKey"] == .string(chat.key), saved?["root"] == .string(root),
                  saved?["file"]?.object?["workspacePath"] == .string(relative),
                  saved?["file"]?.object?["hash"]?.string != nil else { throw WorkspaceClientError.outcomeUnknown }
            return .object(["ok": .boolean(true)])
        }
    }

    /// A picture in the bot's own workspace, as Hermes' data URL read answers it. Lists and text there
    /// have their routes already.
    private func workspacePicture(_ route: String, profile: String, path: String) async throws -> JSON? {
        guard route == "/api/fs/read-data-url" else { return nil }
        let file = try await workspace.files("/api/files/read", profile: profile, path: path).object
        guard let url = file?["data_url"] else { throw WorkspaceClientError.invalidResponse }
        return .object(["dataUrl": url])
    }
}
