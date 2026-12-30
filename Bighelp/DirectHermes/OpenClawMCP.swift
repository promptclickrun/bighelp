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

    /// Correlation material for one browser sign-in. It lives only in the
    /// current editor's memory; never persist, log or display the URL/state.
    struct OAuthAttempt: Identifiable, Equatable {
        let id = UUID()
        let name: String
        let socket: String
        let hash: String
        let authorizationURL: URL
        let redirectURL: URL
        let usesPublicOrigin: Bool
        private let state: String

        init(response: Object, name: String, socket: String, hash: String) throws {
            guard response["status"] == .string("redirect"), response["serverName"] == .string(name),
                  let authorization = Self.webURL(response["authorizationUrl"]?.string),
                  let redirect = Self.webURL(response["redirectUrl"]?.string),
                  redirect.percentEncodedPath == "/oauth/mcp/callback", redirect.query == nil,
                  let publicOrigin = response["usesPublicOrigin"]?.boolean,
                  publicOrigin || (redirect.scheme == "http" && redirect.host == "127.0.0.1" && redirect.port != nil),
                  let state = Self.single("state", in: authorization), Self.safePart(state),
                  Self.single("redirect_uri", in: authorization) == redirect.url?.absoluteString,
                  Self.single("response_type", in: authorization) == "code",
                  let authorizationURL = authorization.url, let redirectURL = redirect.url else {
                throw WorkspaceClientError.invalidResponse
            }
            self.name = name
            self.socket = socket
            self.hash = hash
            self.authorizationURL = authorizationURL
            self.redirectURL = redirectURL
            self.usesPublicOrigin = publicOrigin
            self.state = state
        }

        /// OpenClaw documents this exact redirect as its remote-device fallback.
        /// Never send a callback copied from another server, login or attempt.
        func validatedCallback(_ input: String) throws -> String {
            let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let callback = Self.webURL(value),
                  let target = URLComponents(url: redirectURL, resolvingAgainstBaseURL: false),
                  callback.scheme?.lowercased() == target.scheme?.lowercased(),
                  callback.host?.lowercased() == target.host?.lowercased(),
                  Self.effectivePort(callback) == Self.effectivePort(target),
                  callback.percentEncodedPath == target.percentEncodedPath,
                  Self.single("state", in: callback) == state,
                  let code = Self.single("code", in: callback), Self.safePart(code),
                  (callback.queryItems ?? []).filter({ $0.name == "iss" }).count <= 1,
                  !(callback.queryItems ?? []).contains(where: { $0.name == "error" }) else {
                throw WorkspaceClientError.invalidRequest
            }
            return value
        }

        private static func webURL(_ raw: String?) -> URLComponents? {
            guard let raw, !raw.isEmpty, raw.utf8.count <= 16_384,
                  raw.rangeOfCharacter(from: .controlCharacters) == nil,
                  let parts = URLComponents(string: raw), let host = parts.host?.lowercased(), !host.isEmpty,
                  parts.user == nil, parts.password == nil, parts.fragment == nil,
                  let scheme = parts.scheme?.lowercased(),
                  scheme == "https" || (scheme == "http" && ["127.0.0.1", "localhost", "[::1]", "::1"].contains(host)),
                  parts.port.map({ (1...65_535).contains($0) }) ?? true, parts.url != nil else { return nil }
            return parts
        }

        private static func effectivePort(_ parts: URLComponents) -> Int {
            parts.port ?? (parts.scheme?.lowercased() == "https" ? 443 : 80)
        }

        private static func single(_ key: String, in parts: URLComponents) -> String? {
            let matches = (parts.queryItems ?? []).filter { $0.name == key }
            return matches.count == 1 ? matches[0].value : nil
        }

        private static func safePart(_ value: String) -> Bool {
            !value.isEmpty && value.utf8.count <= 8_192 && value.utf8.allSatisfy { (33...126).contains($0) }
        }
    }

    enum OAuthStart {
        case authorized(Inventory)
        case redirect(OAuthAttempt)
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

    /// The native operator link flow (not the Control UI browser-origin
    /// wizard). The Gateway owns OAuth registration, PKCE and token storage.
    var supportsMCPOAuth: Bool {
        secureTransport && gateway.scopes.contains("operator.admin") &&
            gateway.methods.isSuperset(of: ["mcp.authLogin", "mcp.authStatus", "config.get", "config.patch"])
    }

    private func checkedMCPOAuth(name: String, socket: String, hash: String) async throws -> OpenClawMCP.Inventory {
        guard supportsMCPOAuth else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        guard socket == gateway.connectID, OpenClawMCP.safeName(name) else { throw WorkspaceClientError.ownerChanged }
        let current = try await mcpInventory()
        guard current.socket == socket, current.hash == hash, current.access == .edit,
              let server = current.servers.first(where: { $0.name == name }),
              server.enabled, server.usesOAuth, !server.personal, !server.profile,
              [.stream, .sse].contains(server.transport) else { throw WorkspaceClientError.conflict }
        return current
    }

    func startMCPOAuth(name: String, from snapshot: OpenClawMCP.Inventory) async throws -> OpenClawMCP.OAuthStart {
        try begin(.configEdit)
        defer { end() }
        guard snapshot.access == .edit, let hash = snapshot.hash else { throw WorkspaceClientError.conflict }
        let current = try await checkedMCPOAuth(name: name, socket: snapshot.socket, hash: hash)
        if current.servers.first(where: { $0.name == name })?.signIn == .authorized {
            return .authorized(current)
        }
        let receipt = try await request("mcp.authLogin", ["serverName": .string(name)], mutation: true)
        guard receipt["serverName"] == .string(name) else { throw WorkspaceClientError.outcomeUnknown }
        if receipt["status"] == .string("authorized") {
            let verified = try await checkedMCPOAuth(name: name, socket: snapshot.socket, hash: hash)
            guard verified.servers.first(where: { $0.name == name })?.signIn == .authorized else {
                throw WorkspaceClientError.outcomeUnknown
            }
            return .authorized(verified)
        }
        _ = try await checkedMCPOAuth(name: name, socket: snapshot.socket, hash: hash)
        return .redirect(try .init(response: receipt, name: name, socket: snapshot.socket, hash: hash))
    }

    func pollMCPOAuth(_ attempt: OpenClawMCP.OAuthAttempt) async throws -> OpenClawMCP.Inventory {
        try await checkedMCPOAuth(name: attempt.name, socket: attempt.socket, hash: attempt.hash)
    }

    func completeMCPOAuth(_ attempt: OpenClawMCP.OAuthAttempt, callback: String) async throws -> OpenClawMCP.Inventory {
        try begin(.configEdit)
        defer { end() }
        let validated = try attempt.validatedCallback(callback)
        let current = try await pollMCPOAuth(attempt)
        if current.servers.first(where: { $0.name == attempt.name })?.signIn == .authorized {
            return current
        }
        let receipt = try await request("mcp.authLogin", [
            "serverName": .string(attempt.name), "callbackUrl": .string(validated)
        ], mutation: true)
        guard receipt["serverName"] == .string(attempt.name) else { throw WorkspaceClientError.outcomeUnknown }
        // Even if a browser and this app finish simultaneously, only the
        // Gateway's saved authorization status is proof of success.
        let verified = try await pollMCPOAuth(attempt)
        guard verified.servers.first(where: { $0.name == attempt.name })?.signIn == .authorized else {
            throw WorkspaceClientError.outcomeUnknown
        }
        return verified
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
