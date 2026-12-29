import Foundation
import CryptoKit

/// Ephemeral, per-socket bindings. Assistant text never authorizes a local
/// file read, a URL fetch or access to an artifact in a different session.
@MainActor
final class OpenClawProjectArtifacts {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    struct Source {
        let sessionID: String
        let run: String?
        let sequence: Int?
        let ids: Set<String>

        func matches(_ row: Object) -> Bool {
            if !ids.isEmpty { return row["id"]?.string.map(ids.contains) == true }
            if let sequence { return row["messageSeq"] == .integer(sequence) }
            return run != nil && row["runId"]?.string == run
        }
    }
    struct Entry {
        let profile: String
        let sessionID: String
        let key: String
        let artifact: String
        let size: Int
        let mime: String
    }

    private(set) var sources: [String: Source] = [:]
    private(set) var entries: [String: Entry] = [:]
    private(set) var bytes: [String: Data] = [:]

    static func digest(_ raw: String) -> String {
        SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func bind(_ source: Source, text: String) -> String {
        let reference = source.ids.isEmpty ? (source.sequence.map(String.init) ?? source.run ?? "")
            : source.ids.sorted().joined(separator: "\0")
        let marker = "MEDIA:openclaw/" + Self.digest(source.sessionID + "\0" + reference + "\0" + text)
        if sources.count >= 2_048, let first = sources.keys.first { sources[first] = nil }
        sources[marker] = source
        return text.isEmpty ? marker : text + "\n" + marker
    }

    func register(_ entry: Entry) -> String {
        let id = "oc_" + Self.digest([entry.profile, entry.sessionID, entry.artifact, String(entry.size)].joined(separator: "\0"))
        if entries.count >= 512, let first = entries.keys.first {
            entries[first] = nil
            bytes[first] = nil
        }
        entries[id] = entry
        return id
    }

    func cache(_ data: Data, id: String) {
        while bytes.values.reduce(data.count, { $0 + $1.count }) > 50 * 1_048_576, let first = bytes.keys.first {
            bytes[first] = nil
        }
        bytes[id] = data
    }

    /// A short-lived, socket-issued ticket. Never follow a model-written URL,
    /// a redirect, an alternate origin or a path from another conversation.
    static func validate(_ address: String, key: String, artifact: String) -> Bool {
        guard address.utf8.count <= 4_096, let parts = URLComponents(string: address),
              parts.scheme == nil, parts.host == nil, parts.fragment == nil else { return false }
        func token(_ value: String) -> Bool {
            !value.isEmpty && value.allSatisfy { $0.isASCII && ($0.isNumber || $0.isLetter || "_-".contains($0)) }
        }
        let path = parts.percentEncodedPath.components(separatedBy: "/")
        if path.count == 6, path.prefix(4) == ["", "api", "artifacts", "download"] {
            return parts.query == nil && token(path[4]) && token(path[5])
        }
        guard path.count == 8, path.prefix(5) == ["", "api", "chat", "media", "outgoing"],
              path[5].removingPercentEncoding == key, !key.contains("/"), !key.contains("\\"),
              UUID(uuidString: path[6]) != nil, path[7] == "full",
              ["artifact_managed_image_", "artifact_managed_media_"].contains(where: { artifact == $0 + path[6] }),
              parts.queryItems?.count == 1, let item = parts.queryItems?.first,
              item.name == "mediaTicket", let ticket = item.value?.components(separatedBy: "/"),
              ticket.count == 2 else { return false }
        return ticket.allSatisfy(token)
    }
}

extension OpenClawGateway {
    private var hasArtifacts: Bool {
        methods.isSuperset(of: ["artifacts.list", "artifacts.download", "sessions.describe"])
    }

    /// `sent`: the run sent a file with a `MEDIA:` line. The Gateway takes that line out of the live answer
    /// and names the file in none of its parts; the saved answer shows the line itself for a moment, then
    /// the file as an `attachment` part. Each time the Gateway lists the file under the run and the message,
    /// so the answer is bound to that list, never to a path in its text.
    func artifactText(_ text: String, message: Object?, session: OpenClawSession,
                      run: String? = nil, sequence: Int? = nil, sent: Bool = false) -> String {
        guard hasArtifacts, let message else { return text }
        let content = message["openclawDisplayContent"] ?? message["content"]
        let blocks = (content?.array ?? []).compactMap(\.object).filter {
            ["image", "image_url", "audio", "video", "file", "document", "attachment"].contains($0["type"]?.string ?? "")
        }
        var words = text
        var sent = sent
        if blocks.isEmpty, sequence != nil {
            let lines = text.components(separatedBy: "\n")
            let kept = lines.filter { !$0.hasPrefix("MEDIA:/") }
            if kept.count < lines.count {
                sent = true
                words = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        guard !blocks.isEmpty || sent else { return text }
        let ids = blocks.compactMap { ($0["artifactId"] ?? $0["attachment"]?.object?["artifactId"])?.string }
            .filter { !$0.isEmpty && $0.utf8.count <= 8_192 }
        return artifactState.bind(.init(sessionID: session.id, run: run, sequence: sequence,
            ids: !blocks.isEmpty && ids.count == blocks.count ? Set(ids.prefix(8)) : []), text: words)
    }

    func artifactRPC(_ method: String, _ params: Object) async throws -> Object? {
        guard hasArtifacts else { return nil }
        let profile = try OpenClawWorkspace.required(params["agentId"])
        switch method {
        case "attachments.fetch":
            let id = try OpenClawWorkspace.required(params["attachmentId"])
            guard id.hasPrefix("oc_") else { return nil }
            guard let entry = artifactState.entries[id], entry.profile == profile,
                  let offset = params["offset"]?.integer, offset >= 0, offset < entry.size else {
                throw WorkspaceClientError.invalidRequest
            }
            let session = try await resolve(id: entry.sessionID, profile: profile)
            guard session.key == entry.key else { throw WorkspaceClientError.ownerChanged }
            let data: Data
            if offset > 0, let cached = artifactState.bytes[id] {
                data = cached
            } else {
                data = try await fetchArtifact(entry, session: session)
                artifactState.cache(data, id: id)
            }
            let end = min(offset + 1_048_576, data.count)
            return ["attachmentId": .string(id), "offset": .integer(offset), "byteCount": .integer(data.count),
                    "data": .string(data[offset..<end].base64EncodedString()),
                    "nextOffset": end == data.count ? .null : .integer(end)]
        case "attachments.resolve":
            let items = try OpenClawWorkspace.rows(params["items"])
            guard items.count <= 32 else { throw WorkspaceClientError.invalidRequest }
            let stored = try OpenClawWorkspace.required(params["storedId"])
            guard items.contains(where: { $0["text"]?.string?.contains("MEDIA:openclaw/") == true }) else {
                return nil // Legacy MEDIA:/path is handled by the companion's provenance policy.
            }
            let session = try await resolve(id: stored, profile: profile)
            let rows = try await listArtifacts(session)
            var result: [JSON] = []
            for item in items {
                let text = try OpenClawWorkspace.required(item["text"])
                let marker = String(text.split(separator: "\n", omittingEmptySubsequences: false).last ?? "")
                guard let source = artifactState.sources[marker], source.sessionID == stored else {
                    throw WorkspaceClientError.invalidRequest
                }
                let matches = rows.filter(source.matches).prefix(8)
                let files = matches.compactMap { artifactMetadata($0, session: session) }
                let cleaned = files.isEmpty ? text : String(text.dropLast(min(text.count, marker.count + 1)))
                result.append(.object(["itemId": item["itemId"] ?? .null, "text": .string(cleaned),
                                       "attachments": .array(files)]))
            }
            return ["items": .array(result)]
        case "attachments.recent":
            let limit = params["limit"]?.integer ?? 36
            guard (1...36).contains(limit) else { throw WorkspaceClientError.invalidRequest }
            var recent: [JSON] = []
            for session in try await inventory(profile).prefix(36) {
                let rows = try await listArtifacts(session)
                for row in rows.reversed() where recent.count < limit {
                    guard let mime = row["mimeType"]?.string, mime.hasPrefix("image/") || mime.hasPrefix("video/"),
                          let file = artifactMetadata(row, session: session) else { continue }
                    recent.append(file)
                }
                if recent.count == limit { break }
            }
            return ["items": .array(recent)]
        default: return nil
        }
    }

    private func listArtifacts(_ session: OpenClawSession) async throws -> [Object] {
        try await refresh(session)
        let response = try await call("artifacts.list", [
            "sessionKey": .string(session.key), "messageRole": .string("assistant")
        ])
        try await refresh(session)
        return try OpenClawWorkspace.rows(response.object?["artifacts"]).filter {
            $0["sessionKey"] == .string(session.key)
        }
    }

    private func artifactMetadata(_ row: Object, session: OpenClawSession) -> JSON? {
        guard let id = row["id"]?.string, (1...8_192).contains(id.utf8.count),
              let mode = row["download"]?.object?["mode"]?.string, ["url", "bytes"].contains(mode),
              let count = row["sizeBytes"]?.integer, (1...25 * 1_048_576).contains(count) else { return nil }
        let mime = row["mimeType"]?.string?.lowercased() ?? "application/octet-stream"
        guard !mime.hasPrefix("image/") || count <= 12 * 1_048_576 else { return nil }
        let name = row["title"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let safe = (1...180).contains(name.count) && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\\")
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        let handle = artifactState.register(.init(profile: session.profile, sessionID: session.id, key: session.key,
                                                  artifact: id, size: count, mime: mime))
        var metadata: Object = ["id": .string(handle), "fileName": .string(safe ? name : "OpenClaw attachment"),
                                "mimeType": .string(mime), "byteCount": .integer(count)]
        if let time = row["createdAt"]?.number { metadata["createdAt"] = .number(time / 1000) }
        return .object(metadata)
    }

    private func fetchArtifact(_ entry: OpenClawProjectArtifacts.Entry, session: OpenClawSession) async throws -> Data {
        try await refresh(session)
        var request: Object = ["messageRole": .string("assistant"), "sessionKey": .string(session.key),
                               "artifactId": .string(entry.artifact)]
        if entry.size > 2_500_000 { request["transport"] = .string("http") }
        let response = try await call("artifacts.download", request).object
        guard let row = response?["artifact"]?.object, row["id"] == .string(entry.artifact),
              row["sessionKey"] == .string(session.key), row["sizeBytes"]?.integer == entry.size,
              (row["mimeType"]?.string?.lowercased() ?? "application/octet-stream") == entry.mime else {
            throw WorkspaceClientError.invalidResponse
        }
        let data: Data
        if response?["encoding"] == .string("base64"), let encoded = response?["data"]?.string,
           let decoded = Data(base64Encoded: encoded) {
            data = decoded
        } else if let url = response?["url"]?.string, let downloadArtifact,
                  OpenClawProjectArtifacts.validate(url, key: session.key, artifact: entry.artifact) {
            data = try await downloadArtifact(url, entry.size)
        } else { throw WorkspaceClientError.invalidResponse }
        guard data.count == entry.size else { throw WorkspaceClientError.invalidResponse }
        try await refresh(session)
        return data
    }
}
