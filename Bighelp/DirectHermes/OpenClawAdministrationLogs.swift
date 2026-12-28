import Foundation

extension OpenClawAdministration {
    struct LogFile: Equatable, Identifiable {
        let id: String
        let name: String
        let size: Int
        fileprivate let socket: String
    }

    struct LogPage {
        let lines: [String]
        let cursor: Int
        let end: Bool
        let truncated: Bool
    }

    var supportsArchives: Bool {
        gateway.methods.contains("bighelp.logs") && gateway.scopes.contains("operator.admin")
    }

    func archives() async throws -> [LogFile] {
        guard supportsArchives else { return [] }
        let value = try await request("bighelp.logs", ["action": .string("list")])
        let rows = try OpenClawWorkspace.rows(value["files"])
        guard rows.count <= 366 else { throw WorkspaceClientError.capacityExceeded }
        var seen = Set<String>()
        return try rows.map {
            guard let id = $0["id"]?.string, id.utf8.count == 64, id.allSatisfy(\.isHexDigit),
                  seen.insert(id).inserted, let name = $0["name"]?.string,
                  name.range(of: #"^openclaw-[0-9]{4}-[0-9]{2}-[0-9]{2}\.log$"#, options: .regularExpression) != nil,
                  let size = $0["size"]?.integer, size >= 0 else { throw WorkspaceClientError.invalidResponse }
            return LogFile(id: id, name: name, size: size, socket: gateway.connectID)
        }
    }

    /// logs.tail moves its cursor forward only. The plugin supplies older
    /// pages when the requested range extends beyond the native 1 MB tail.
    func logs(archive: LogFile?, cursor: Int?) async throws -> LogPage {
        let value: Object
        let next: Int
        if let archive {
            guard supportsArchives, archive.socket == gateway.connectID else { throw WorkspaceClientError.ownerChanged }
            let offset = cursor ?? 0
            value = try await request("bighelp.logs", [
                "action": .string("read"), "id": .string(archive.id), "offset": .integer(offset)
            ])
            guard value["id"] == .string(archive.id), value["offset"] == .integer(offset),
                  let position = value["next"]?.integer, position >= offset,
                  position > offset || value["end"] == .boolean(true) else { throw WorkspaceClientError.invalidResponse }
            next = position
        } else {
            var fields: Object = ["limit": .integer(5_000), "maxBytes": .integer(1_000_000)]
            fields["cursor"] = cursor.map(JSON.integer)
            value = try await request("logs.tail", fields)
            guard let position = value["cursor"]?.integer, position >= 0 else {
                throw WorkspaceClientError.invalidResponse
            }
            next = position
        }
        guard let lines = value["lines"]?.array, lines.count <= 5_000 else {
            throw WorkspaceClientError.invalidResponse
        }
        let output = await Task.detached { OpenClawWorkspace.logRows(lines) }.value
        try check()
        return LogPage(lines: output, cursor: next, end: value["end"] == .boolean(true),
            truncated: value["truncated"] == .boolean(true) || value["reset"] == .boolean(true))
    }
}
