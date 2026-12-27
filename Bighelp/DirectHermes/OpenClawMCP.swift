import Foundation

/// OpenClaw's saved MCP registry is shared by all agents. Even standard
/// operator sessions can read its filtered projection from config.get.
/// Never retain URLs, commands, environment, headers or the full snapshot.
enum OpenClawMCP {
    typealias Object = [String: BighelpJSONValue]

    enum Transport: String, CaseIterable {
        case local = "stdio", sse, stream = "streamable-http", unknown

        var title: String {
            switch self {
            case .local: "Local process"
            case .sse: "HTTP with server-sent events"
            case .stream: "Streamable HTTP"
            case .unknown: "Transport unavailable"
            }
        }
    }

    enum SignIn: String {
        case authorized, unauthenticated, unavailable
    }

    struct Server: Identifiable, Equatable {
        let name: String
        let transport: Transport
        let enabled: Bool
        let filter: Bool
        let requestTimeout: Int?
        let connectTimeout: Int?
        let parallel: Bool?
        let usesOAuth: Bool
        let personal: Bool
        let profile: Bool
        var signIn: SignIn?
        var id: String { name }

        var summary: BighelpJSONValue {
            .object(["name": .string(name), "enabled": .boolean(enabled), "args": .array([]),
                     "transport": .string(transport.rawValue)])
        }
    }

    struct Inventory {
        enum Access { case edit, readOnly, pending, invalid, unsupported }
        let socket: String
        let hash: String?
        let access: Access
        let servers: [Server]
        let omitted: Int
    }

    static func safeName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.utf8.count <= 160 &&
            !name.contains("://") && !name.contains("__OPENCLAW_REDACTED__") &&
            !["__proto__", "constructor", "prototype", "$include"].contains(name) &&
            name.rangeOfCharacter(from: .controlCharacters) == nil &&
            HermesLogRedactor.redact(name) == name
    }

    /// Non-admin config.get uses Booleans in place of filter and TLS
    /// configuration. The authored and effective forms contain objects.
    static func servers(_ response: Object) throws -> (rows: [Server], omitted: Int) {
        guard let config = response["config"]?.object ?? response["sourceConfig"]?.object ??
                response["runtimeConfig"]?.object else { throw WorkspaceClientError.invalidResponse }
        guard let mcp = config["mcp"] else { return ([], 0) }
        guard let block = mcp.object else { throw WorkspaceClientError.invalidResponse }
        guard let field = block["servers"] else { return ([], 0) }
        guard let servers = field.object else { throw WorkspaceClientError.invalidResponse }
        guard servers.count <= 4_096 else { throw WorkspaceClientError.capacityExceeded }
        let rows = servers.keys.sorted().compactMap { name -> Server? in
            guard safeName(name), let row = servers[name]?.object,
                  row["enabled"] == nil || row["enabled"]?.boolean != nil else { return nil }
            let transport: Transport
            if let explicit = row["transport"] {
                transport = Transport(rawValue: explicit.string?.lowercased() ?? "") ?? .unknown
            } else if row["url"]?.string != nil {
                transport = .sse
            } else {
                transport = row["command"]?.string == nil ? .unknown : .local
            }
            let filter = row["toolFilter"]
            let oauth = row["oauth"]?.object
            return Server(name: name, transport: transport, enabled: row["enabled"] != .boolean(false),
                          filter: filter?.boolean ?? (filter?.object?.isEmpty == false),
                          requestTimeout: row["requestTimeoutMs"]?.integer, connectTimeout: row["connectionTimeoutMs"]?.integer,
                          parallel: row["supportsParallelToolCalls"]?.boolean, usesOAuth: row["auth"] == .string("oauth"),
                          personal: oauth?["identity"] == .string("per-requester"), profile: oauth?["authProfileId"] != nil)
        }
        return (rows, servers.count - rows.count)
    }

    struct Draft {
        var name = ""
        var transport = Transport.stream
        var url = ""
        var command = ""
        var arguments = ""
        var oauth = false
        var enabled = false

        func fields() throws -> Object {
            guard OpenClawMCP.safeName(name), name == name.trimmingCharacters(in: .whitespacesAndNewlines) else {
                throw WorkspaceClientError.invalidRequest
            }
            var output: Object = ["enabled": .boolean(enabled), "transport": .string(transport.rawValue)]
            switch transport {
            case .local:
                guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      command.utf8.count <= 2_048, command.rangeOfCharacter(from: .controlCharacters) == nil,
                      arguments.utf8.count <= 32_768, !arguments.contains("\0") else {
                    throw WorkspaceClientError.invalidRequest
                }
                output["command"] = .string(command)
                output["args"] = .array(arguments.split(whereSeparator: \.isNewline).map { .string(String($0)) })
            case .sse, .stream:
                guard url.utf8.count <= 4_096, let parts = URLComponents(string: url),
                      ["http", "https"].contains(parts.scheme?.lowercased()), parts.host?.isEmpty == false,
                      parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else {
                    throw WorkspaceClientError.invalidRequest
                }
                output["url"] = .string(url)
                if oauth { output["auth"] = .string("oauth") }
            case .unknown: throw WorkspaceClientError.invalidRequest
            }
            return output
        }
    }

    enum Change {
        case enable(String, Bool)
        case add(Draft)
        case remove(String)

        var name: String {
            switch self {
            case .enable(let name, _), .remove(let name): name
            case .add(let draft): draft.name
            }
        }
    }
}

extension OpenClawAdministration {
    func mcpInventory() async throws -> OpenClawMCP.Inventory {
        let response = try await request("config.get", [:])
        var (rows, omitted) = try OpenClawMCP.servers(response)
        let hash = response["hash"]?.string
        let access: OpenClawMCP.Inventory.Access
        if response["valid"] == .boolean(false) {
            access = .invalid
        } else if response["applyFailed"] == .boolean(true) ||
                    (response["appliedConfigHash"] != nil && response["appliedConfigHash"] != response["configRevisionHash"]) {
            access = .pending
        } else if !gateway.scopes.contains("operator.admin") {
            access = .readOnly
        } else if capabilities.contains(.configEdit), response["valid"] == .boolean(true),
                  hash?.isEmpty == false, response["sourceConfig"]?.object != nil,
                  response["config"]?.object != nil, gateway.methods.contains("agents.list") {
            access = .edit
        } else { access = .unsupported }

        // A saved OAuth grant is not proof of a working connection. A failed
        // status call must not hide otherwise readable server definitions.
        if access != .pending, access != .invalid, rows.contains(where: { $0.enabled && $0.usesOAuth }),
           gateway.methods.contains("mcp.authStatus") {
            let result = try? await request("mcp.authStatus", [:])
            try check()
            var states: [String: OpenClawMCP.SignIn] = [:]
            for value in result?["servers"]?.array ?? [] {
                guard let item = value.object, let name = item["serverName"]?.string else { continue }
                let state = OpenClawMCP.SignIn(rawValue: item["state"]?.string ?? "") ?? .unavailable
                states[name] = states[name] == nil ? state : .unavailable
            }
            for i in rows.indices where rows[i].usesOAuth && rows[i].enabled && !rows[i].personal && !rows[i].profile {
                rows[i].signIn = states[rows[i].name] ?? .unavailable
            }
        }
        return .init(socket: gateway.connectID, hash: hash, access: access, servers: rows, omitted: omitted)
    }

    func changeMCP(_ change: OpenClawMCP.Change, from snapshot: OpenClawMCP.Inventory) async throws -> OpenClawMCP.Inventory {
        try begin(.configEdit)
        defer { end() }
        guard snapshot.socket == gateway.connectID, snapshot.access == .edit else { throw WorkspaceClientError.ownerChanged }
        let name = change.name
        let previous = snapshot.servers.first { $0.name == name }
        let value: JSON
        let expected: Bool?
        switch change {
        case .add(let draft):
            guard previous == nil, snapshot.omitted == 0 else { throw WorkspaceClientError.conflict }
            value = .object(try draft.fields())
            expected = draft.enabled
        case .enable(_, let enabled):
            guard let previous, previous.enabled != enabled else { throw WorkspaceClientError.conflict }
            value = .object(["enabled": .boolean(enabled)])
            expected = enabled
        case .remove:
            guard previous != nil else { throw WorkspaceClientError.conflict }
            value = .null
            expected = nil
        }
        let before = try await settings()
        guard before.hash == snapshot.hash else { throw WorkspaceClientError.conflict }
        let after = try await patch(["mcp": .object(["servers": .object([name: value])])], settings: before)
        guard let updated = try? await mcpInventory(), updated.hash == after.hash,
              updated.servers.first(where: { $0.name == name })?.enabled == expected else {
            throw WorkspaceClientError.outcomeUnknown
        }
        return updated
    }
}
