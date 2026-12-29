import Foundation

extension OpenClawGateway {
    var administrationCapabilities: Set<WorkspaceCapability> {
        guard scopes.contains("operator.admin") else { return [] }
        var result: Set<WorkspaceCapability> = []
        if methods.isSuperset(of: ["config.get", "config.patch"]) {
            result.formUnion([.configEdit, .webhooksEdit])
            if methods.contains("skills.status") { result.insert(.skillsEdit) }
        }
        if methods.isSuperset(of: ["models.authStatus", "models.authSetApiKey", "models.authLogout"]) {
            result.insert(.keysEdit)
        }
        if methods.isSuperset(of: ["skills.status", "skills.upload.begin", "skills.upload.chunk",
                                   "skills.upload.commit", "skills.install", "config.get"]) {
            result.insert(.skillsImport)
        }
        return result
    }
}

/// An editor belongs to a single socket and the bot that opened it. All changes
/// use fixed native methods. Responses containing secrets stay out of UI state.
@MainActor
final class OpenClawAdministration {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]
    let gateway: OpenClawGateway
    let profile: String
    let baseURL: URL?
    let secureTransport: Bool
    private let isCurrent: @MainActor () -> Bool
    private var changing = false

    var capabilities: Set<WorkspaceCapability> { gateway.administrationCapabilities }
    var active: Bool { isCurrent() }

    init(gateway: OpenClawGateway, profile: String, secureTransport: Bool = true, baseURL: URL? = nil,
         isCurrent: @escaping @MainActor () -> Bool) {
        self.gateway = gateway
        self.profile = profile
        self.baseURL = baseURL
        self.secureTransport = secureTransport
        self.isCurrent = isCurrent
    }

    func check() throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw WorkspaceClientError.ownerChanged }
    }

    func agentID() async throws -> String {
        try check()
        let roster = try await gateway.workspace.roster(refresh: true)
        try check()
        guard let agent = roster.first(where: { $0.profile == profile }),
              !["__proto__", "constructor", "prototype"].contains(agent.id) else {
            throw WorkspaceClientError.ownerChanged
        }
        return agent.id
    }

    func request(_ method: String, _ params: Object, mutation: Bool = false) async throws -> Object {
        try check()
        guard gateway.methods.contains(method), !mutation || gateway.scopes.contains("operator.admin") else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        let value: JSON
        do { value = try await gateway.call(method, params) }
        catch {
            // A disconnect can follow persistence. Never replay a write or
            // display remote diagnostics which may echo a submitted secret.
            throw mutation ? WorkspaceClientError.outcomeUnknown : WorkspaceClientError.transportUnavailable
        }
        try check()
        guard let result = value.object else {
            throw mutation ? WorkspaceClientError.outcomeUnknown : WorkspaceClientError.invalidResponse
        }
        return result
    }

    func begin(_ capability: WorkspaceCapability) throws {
        try check()
        guard capabilities.contains(capability) else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        guard !changing else { throw WorkspaceClientError.conflict }
        changing = true
    }

    func end() { changing = false }

    static func validName(_ name: String, max: Int = 100) -> Bool {
        guard let first = name.first, first.isLetter || first.isNumber, name.utf8.count <= max else { return false }
        return name.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
            (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    static func validSecret(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 8_192 &&
            value.utf8.allSatisfy { (33...126).contains($0) } && value != "__OPENCLAW_REDACTED__"
    }
}

// MARK: This Gateway

extension OpenClawAdministration {
    struct GatewayFacts: Equatable {
        let version: String
        /// A newer version the Gateway has found.
        let updateAvailable: String?
        let canRestart: Bool
    }

    /// For the computer's page: the Gateway's version, a newer one it has found, and whether this
    /// pairing may restart it. The Gateway answers update and restart calls only for an admin pairing.
    func gatewayFacts() async throws -> GatewayFacts {
        guard let version = try await request("status", [:])["runtimeVersion"]?.string,
              !version.isEmpty, version.utf8.count <= 64 else { throw WorkspaceClientError.invalidResponse }
        let admin = gateway.scopes.contains("operator.admin")
        var newer: String?
        if admin, gateway.methods.contains("update.status") {
            // A check that fails leaves the row out. The version still shows.
            newer = (try? await request("update.status", [:]))?["updateAvailable"]?.object?["latestVersion"]?.string
        }
        return GatewayFacts(version: version,
                            updateAvailable: newer.flatMap { $0 == version || $0.isEmpty || $0.utf8.count > 64 ? nil : $0 },
                            canRestart: admin && gateway.methods.contains("gateway.restart.request"))
    }

    /// Restarts the Gateway process and nothing else on the computer. Every device hears `shutdown`
    /// next and connects again, this one too.
    func restartGateway() async throws {
        let reply = try await request("gateway.restart.request", ["reason": .string("bighelp"),
            "note": .string("Restarted from Bighelp")], mutation: true)
        guard reply["ok"] == .boolean(true) else { throw WorkspaceClientError.outcomeUnknown }
    }
}

// MARK: Provider credentials

extension OpenClawAdministration {
    struct Provider: Identifiable, Equatable {
        let id: String
        let savedKeys: [String]
        let canAdd: Bool
    }

    func providers() async throws -> [Provider] {
        let id = try await agentID()
        return try await providerList(id)
    }

    private func providerList(_ id: String) async throws -> [Provider] {
        let response = try await request("models.authStatus", ["agentId": .string(id)])
        let capabilities = try OpenClawWorkspace.rows(response["providerCapabilities"] ?? .array([]))
        let rows = try OpenClawWorkspace.rows(response["providers"])
        guard capabilities.count <= 500, rows.count <= 500 else { throw WorkspaceClientError.capacityExceeded }
        var keys: [String: [String]] = [:]
        var writable = Set<String>()
        var occupied = Set<String>()
        for row in capabilities where row["apiKeySupported"] == .boolean(true) {
            if let name = row["provider"]?.string, Self.validName(name) { writable.insert(name) }
        }
        for row in rows {
            guard let name = row["provider"]?.string, Self.validName(name),
                  (row["authProvider"]?.string ?? name) == name else { continue }
            let profiles = try OpenClawWorkspace.rows(row["profiles"] ?? .array([]))
            guard profiles.count <= 100 else { throw WorkspaceClientError.capacityExceeded }
            for profile in profiles {
                if profile["profileId"] == .string(name + ":bighelp") { occupied.insert(name) }
                guard profile["type"] == .string("api_key"), profile["source"] == .string("saved"),
                      profile["logoutSupported"] == .boolean(true), let profileID = profile["profileId"]?.string,
                      profileID.hasPrefix(name + ":"), profileID.utf8.count <= 200,
                      profileID.utf8.allSatisfy({ (33...126).contains($0) }) else { continue }
                keys[name, default: []].append(profileID)
            }
        }
        return writable.union(keys.keys).sorted().map {
            Provider(id: $0, savedKeys: Array(Set(keys[$0] ?? [])).sorted(), canAdd: writable.contains($0) && !occupied.contains($0))
        }
    }

    func saveKey(provider: String, replacing profileID: String?, key: String) async throws {
        try begin(.keysEdit)
        defer { end() }
        guard Self.validSecret(key), Self.validName(provider) else { throw WorkspaceClientError.invalidRequest }
        let agent = try await agentID()
        let target = profileID ?? provider + ":bighelp"
        guard let row = try await providerList(agent).first(where: { $0.id == provider }),
              profileID == nil ? row.canAdd && !row.savedKeys.contains(target) : row.savedKeys.contains(target)
        else { throw WorkspaceClientError.conflict }
        let receipt = try await request("models.authSetApiKey", [
            "agentId": .string(agent), "provider": .string(provider), "profileId": .string(target), "apiKey": .string(key)
        ], mutation: true)
        guard receipt["provider"] == .string(provider), receipt["profileId"] == .string(target),
              let updated = try? await providerList(agent),
              updated.contains(where: { $0.id == provider && $0.savedKeys.contains(target) }) else {
            throw WorkspaceClientError.outcomeUnknown
        }
    }

    func removeKey(provider: String, profileID: String) async throws {
        try begin(.keysEdit)
        defer { end() }
        let agent = try await agentID()
        guard try await providerList(agent).contains(where: {
            $0.id == provider && $0.savedKeys.contains(profileID)
        }) else { throw WorkspaceClientError.conflict }
        // profileIds and credentialType are mutually exclusive. Omitting the
        // selector would also remove unrelated sign-ins for this provider.
        let receipt = try await request("models.authLogout", [
            "agentId": .string(agent), "provider": .string(provider), "profileIds": .array([.string(profileID)])
        ], mutation: true)
        guard receipt["provider"] == .string(provider), receipt["removedProfiles"] == .array([.string(profileID)]),
              let updated = try? await providerList(agent),
              !updated.contains(where: { $0.id == provider && $0.savedKeys.contains(profileID) }) else {
            throw WorkspaceClientError.outcomeUnknown
        }
    }
}
