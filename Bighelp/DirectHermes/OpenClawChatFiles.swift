import CryptoKit
import Foundation
import UniformTypeIdentifiers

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
        let home = OpenClawWorkspace.folder(agent.row)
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

// MARK: - A bot's Files tab

extension OpenClawGateway {
    /// A short-lived address for one file in a bot's folder, of any kind and size, that also gives parts of
    /// it. The Gateway hands these out only through a chat, and any of the bot's chats that works in that
    /// folder will do. Nil when the bot has none, or the Gateway has no such call (before 2026.10).
    func fileAddress(_ path: String, profile: String) async throws -> String? {
        guard methods.contains("sessions.files.download") else { return nil }
        let agent = try await workspace.agent(profile)
        let home = OpenClawWorkspace.folder(agent.row)
        let relative = try OpenClawWorkspace.place(path, in: home)
        guard !relative.isEmpty else { throw WorkspaceClientError.invalidRequest }
        // The open chat first, then the one used last. A chat with no folder of its own works in the bot's.
        func reader(_ chats: [OpenClawSession]) -> OpenClawSession? {
            chats.filter { ($0.summary["cwd"]?.string ?? home) == home }.max { lhs, rhs in
                lhs.attached == rhs.attached
                    ? (lhs.row["updatedAt"]?.number ?? 0) < (rhs.row["updatedAt"]?.number ?? 0) : rhs.attached
            }
        }
        func address(_ chat: OpenClawSession) async throws -> String {
            let reply = try await call("sessions.files.download", ["sessionKey": .string(chat.key),
                "agentId": .string(agent.id), "path": .string(relative)]).object
            guard reply?["filename"]?.string == relative.components(separatedBy: "/").last, let url = reply?["url"]?.string,
                  OpenClawProjectArtifacts.validate(url, key: chat.key, artifact: "") else {
                throw WorkspaceClientError.invalidResponse
            }
            return url
        }
        // A chat this connection has read may be gone by now, so a refusal reads the bot's chats again.
        let known = sessions.values.filter { $0.profile == profile && keyIndex[$0.key] == $0.id }
        if let chat = reader(known), let url = try? await address(chat) { return url }
        try Task.checkCancellation()
        guard let chat = reader(try await inventory(profile)) else { return nil }
        return try await address(chat)
    }
}

/// A bot's Files tab on an OpenClaw computer. The Gateway lists the bot's folder and gives its files
/// itself, so this needs no plugin and is the same with one. Hermes' tab reads its plugin's routes and
/// the dashboard's downloads (`DirectHermesManagedFilesClient`), which a Gateway has not.
@MainActor
final class OpenClawBotFiles {
    /// The largest file a preview holds. Videos and songs play from their address at any size.
    nonisolated static let maximumBytes = ChatAttachment.maximumAgentBytes

    /// The bot has no chat yet, and the Gateway gives a file like this one only through a chat.
    struct NeedsChat: Error, Equatable, LocalizedError {
        let name: String
        var errorDescription: String? {
            String(localized: "Start a chat with this bot first. Then \(name) opens here.")
        }
    }

    private let gateway: OpenClawGateway
    private let agentID: String
    private let owner: WorkspaceOwner
    private let currentOwner: @MainActor () -> WorkspaceOwner?
    /// Addresses of what is playing. A player reads a file in many parts, each from the same one.
    private var addresses: [String: String] = [:]

    init(gateway: OpenClawGateway, agentID: String, owner: WorkspaceOwner,
         currentOwner: @escaping @MainActor () -> WorkspaceOwner?) {
        self.gateway = gateway
        self.agentID = agentID
        self.owner = owner
        self.currentOwner = currentOwner
    }

    var ownsScope: Bool { currentOwner() == owner }
    /// Whether videos and songs play without being read whole first.
    var streams: Bool { gateway.methods.contains("sessions.files.download") && gateway.downloadPart != nil }

    func list(path: String?) async throws -> HermesManagedFileDirectory {
        let answer = try await owned { try await self.gateway.workspace.files("/api/files", profile: self.agentID, path: path).object }
        guard let folder = answer?["path"]?.string else { throw WorkspaceClientError.invalidResponse }
        let files = try OpenClawWorkspace.rows(answer?["entries"]).map { row -> HermesManagedFile in
            guard let name = row["name"]?.string, let path = row["path"]?.string,
                  let isDirectory = row["is_directory"]?.boolean else { throw WorkspaceClientError.invalidResponse }
            // The Gateway says a file's type only with the file, and a row's symbol and player need it before.
            // Apple takes a TypeScript file's ending for a video's.
            let ending = (name as NSString).pathExtension.lowercased()
            let type = isDirectory || ["ts", "mts"].contains(ending) ? nil : UTType(filenameExtension: ending)?.preferredMIMEType
            return .init(path: path, name: name, isDirectory: isDirectory, byteCount: isDirectory ? nil : row["size"]?.integer,
                         modifiedAt: Date(timeIntervalSince1970: row["mtime"]?.number ?? 0), mimeType: type)
        }
        return .init(path: folder, parent: answer?["parent"]?.string, files: files)
    }

    func download(_ file: HermesManagedFile) async throws -> HermesManagedFileContents {
        guard !file.isDirectory, let size = file.byteCount, (1...Self.maximumBytes).contains(size) else {
            throw DirectHermesManagedFilesError.fileTooLarge(limit: Self.maximumBytes)
        }
        let bytes = try await owned {
            if let address = try await self.gateway.fileAddress(file.path, profile: self.agentID),
               let fetch = self.gateway.downloadArtifact {
                // The bot may have written on since the list was read. What it holds now is what opens.
                return try await fetch(address, Self.maximumBytes)
            }
            return try await self.withoutAChat(file)
        }
        guard !bytes.isEmpty else { throw WorkspaceClientError.invalidResponse }
        return .init(file: file, bytes: bytes,
                     sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
    }

    /// Text up to 256 KB and pictures up to 5 MB are what the Gateway gives of a folder no chat works in.
    private func withoutAChat(_ file: HermesManagedFile) async throws -> Data {
        do {
            let answer = try await gateway.workspace.files("/api/files/read", profile: agentID, path: file.path).object
            guard let url = answer?["data_url"]?.string, let cut = url.range(of: ";base64,"),
                  let bytes = Data(base64Encoded: String(url[cut.upperBound...])) else {
                throw WorkspaceClientError.invalidResponse
            }
            return bytes
        } catch DirectHermesError.rpcRejected(code: -32000, _) where gateway.methods.contains("sessions.files.download") {
            throw NeedsChat(name: file.name)
        }
    }

    func probeStream(_ file: HermesManagedFile) async throws -> HermesManagedMediaProbe {
        addresses[file.path] = try await address(file)
        return .init(file: file, acceptsByteRanges: true)
    }

    func readMediaRange(_ file: HermesManagedFile, range: Range<Int>) async throws -> HermesManagedFileRange {
        guard let size = file.byteCount, let fetch = gateway.downloadPart, range.lowerBound >= 0, !range.isEmpty,
              range.upperBound <= size, range.count <= Self.maximumBytes else {
            throw DirectHermesManagedFilesError.invalidPath
        }
        let bytes = try await owned {
            // An address lasts five minutes and a song can last longer, so one refusal gets a new address.
            if let known = self.addresses[file.path], let part = try? await fetch(known, range, size) { return part }
            try Task.checkCancellation()
            let fresh = try await self.address(file)
            self.addresses[file.path] = fresh
            return try await fetch(fresh, range, size)
        }
        guard bytes.count == range.count else { throw WorkspaceClientError.invalidResponse }
        return .init(file: file, requested: range, totalByteCount: size, bytes: bytes)
    }

    private func address(_ file: HermesManagedFile) async throws -> String {
        guard let address = try await owned({ try await self.gateway.fileAddress(file.path, profile: self.agentID) }) else {
            throw NeedsChat(name: file.name)
        }
        return address
    }

    /// An answer for a computer or sign-in that is no longer the one in use is dropped.
    private func owned<Value>(_ work: () async throws -> Value) async throws -> Value {
        guard ownsScope else { throw DirectHermesManagedFilesError.ownerChanged }
        let value = try await work()
        try Task.checkCancellation()
        guard ownsScope else { throw DirectHermesManagedFilesError.ownerChanged }
        return value
    }
}
