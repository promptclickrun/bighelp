import Foundation

/// The Gateway, not the phone, owns account credentials, supported sign-in
/// methods and model entitlements. This projection never retains raw profiles
/// or accepts a sign-in method that the current Gateway has not offered.
enum OpenClawProviderAccounts {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    struct Choice: Identifiable, Equatable {
        enum Kind: String { case oauth, deviceCode = "device-code", secret }
        let id: String
        let pluginID: String
        let provider: String
        let brand: String
        let label: String
        let kind: Kind
        let featured: Bool
    }

    struct Account: Identifiable, Equatable {
        let id: String
        var name: String
        var brand: String
        var status: String?
        var plan: String?
        var nativeSignIn = false
        var choices = [Choice]()
        var apiKey = false
        var canAddKey = false
        var plugin: OpenClawPlugins.Entry?
        var isConnected: Bool { ["ok", "static", "expiring"].contains(status ?? "") }
        var needsReconnect: Bool { status == "expired" }
    }

    struct Inventory: Equatable {
        let agent: String
        let socket: String
        let accounts: [Account]
        let canLogin: Bool
        let canSaveKey: Bool
        let plugins: OpenClawPlugins.Inventory?
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.agent == rhs.agent && lhs.socket == rhs.socket && lhs.accounts == rhs.accounts &&
            lhs.canLogin == rhs.canLogin && lhs.canSaveKey == rhs.canSaveKey &&
            lhs.plugins?.generation == rhs.plugins?.generation
        }
    }

    /// The bundled OpenAI provider exposes two distinct ChatGPT logins. Only
    /// its Codex login supplies the subscription credential for GPT-Live.
    /// Identity-only SIWC and Platform API credentials are not alternatives.
    enum LoginStartError: Error, Equatable {
        case setupBusy
        case notAdmitted
    }

    /// The stock host CLI can import an existing Codex credential; the
    /// Gateway's credential-only wizard deliberately cannot do that import.
    static func codexImportCommand(agent: String) -> String? {
        guard identifier(agent) == agent else { return nil }
        return "openclaw models auth login --provider openai --method oauth --agent \(agent)"
    }

    static func codexLiveLogin(_ inventory: Inventory) -> Choice? {
        guard inventory.canLogin else { return nil }
        return inventory.accounts.first(where: { $0.id == "openai" })?.choices.first {
            $0.id == "openai/openai" && $0.pluginID == "openai" &&
            $0.provider == "openai" && $0.brand == "openai" &&
            ($0.kind == .deviceCode || $0.kind == .oauth)
        }
    }

    static func catalogIsComplete(_ response: Object, provider: String) -> Bool {
        let relevant = provider == "anthropic" ? Set(["anthropic", "claude-cli"]) : Set([provider])
        let pending = response["pendingProviders"]?.array?.compactMap(\.string) ?? []
        if pending.contains(where: relevant.contains) { return false }
        if response["refreshFailed"] == .boolean(true) {
            guard let failures = response["refreshFailures"]?.array, !failures.isEmpty else { return false }
            if failures.contains(where: { item in
                guard let name = item.object?["provider"]?.string else { return true }
                return relevant.contains(name)
            }) { return false }
        }
        return true
    }

    struct BotModels: Identifiable, Equatable {
        let id: String
        let name: String
        let models: [String]
        let verified: Bool
    }

    static func identifier(_ value: String?) -> String? {
        guard let value, (1...100).contains(value.utf8.count),
              value.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil,
              !["constructor", "__proto__", "prototype"].contains(value) else { return nil }
        return value
    }

    static func text(_ value: JSON?, maximum: Int = 200) -> String? {
        guard let string = value?.string, !string.isEmpty, string.utf8.count <= maximum,
              !string.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return string
    }

    /// The model catalogue reports successful account/plan discovery or its
    /// unavailability; absent status is not a configured credential.
    @MainActor static func project(_ response: Object, plugins: [OpenClawPlugins.Entry]) throws -> [Account] {
        guard response["unavailable"] == nil else { throw WorkspaceClientError.transportUnavailable }
        let status = try OpenClawWorkspace.rows(response["providers"])
        let capabilities = try OpenClawWorkspace.rows(response["providerCapabilities"] ?? .array([]))
        guard status.count <= 500, capabilities.count <= 500 else { throw WorkspaceClientError.capacityExceeded }
        var accounts: [String: Account] = [:]
        for row in status {
            guard let id = identifier(row["provider"]?.string) else { continue }
            guard accounts[id] == nil else { throw WorkspaceClientError.invalidResponse }
            let state = row["status"]?.string
            let profiles = try OpenClawWorkspace.rows(row["profiles"] ?? .array([]))
            guard profiles.count <= 128 else { throw WorkspaceClientError.capacityExceeded }
            let plans = Set(profiles.filter { ["ok", "static", "expiring"].contains($0["status"]?.string ?? "") }
                .compactMap { text($0["planLabel"], maximum: 80) })
            let plan = plans.count == 1 ? plans.first : nil
            accounts[id] = .init(id: id, name: AIProviderBrandRegistry.displayName(id: id, authoritativeName: text(row["displayName"])),
                brand: id, status: ["ok", "static", "missing", "expiring", "expired"].contains(state ?? "") ? state : nil,
                plan: plan, nativeSignIn: row["nativeAuth"]?.object != nil)
        }
        for row in capabilities {
            guard let id = identifier(row["provider"]?.string) else { continue }
            var account = accounts[id] ?? .init(id: id, name: AIProviderBrandRegistry.displayName(id: id, authoritativeName: text(row["quickApiKeyGroupLabel"])),
                brand: id, status: nil, plan: nil)
            account.apiKey = row["apiKeySupported"] == .boolean(true) && row["quickApiKeySetup"] != .boolean(false)
            let existingStatus = status.first { $0["provider"]?.string == id || $0["authProvider"]?.string == id }
            let profiles = try OpenClawWorkspace.rows(existingStatus?["profiles"] ?? .array([]))
            account.canAddKey = account.apiKey && !profiles.contains { $0["profileId"] == .string(id + ":bighelp") }
            let methods = try OpenClawWorkspace.rows(row["loginOptions"] ?? .array([]))
            guard methods.count <= 128 else { throw WorkspaceClientError.capacityExceeded }
            var seen = Set<String>()
            account.choices = methods.compactMap { option in
                guard let methodID = text(option["id"], maximum: 256), let plugin = identifier(option["pluginId"]?.string),
                      let brand = identifier(option["brandId"]?.string), let label = text(option["label"]),
                      let kind = Choice.Kind(rawValue: option["kind"]?.string ?? ""),
                      methodID.hasPrefix(plugin + "/"), methodID.split(separator: "/", omittingEmptySubsequences: false).count == 2,
                      seen.insert(methodID).inserted else { return nil }
                return Choice(id: methodID, pluginID: plugin, provider: id, brand: brand, label: label,
                              kind: kind, featured: option["featured"] == .boolean(true))
            }.sorted { ($0.featured ? 0 : 1, $0.label) < ($1.featured ? 0 : 1, $1.label) }
            accounts[id] = account
        }
        // Associate only actual provider entries, never an unrelated toolkit
        // with a matching brand. Official catalogue provider category or the
        // exact bundled provider IDs join the known auth-provider rows.
        let branded: Set<String> = ["openai", "anthropic", "github-copilot"]
        for entry in plugins where entry.origin == "bundled" || entry.officialInstall {
            let known = branded.contains(entry.id) || entry.category == "provider" || entry.category == "model-provider" ||
                accounts[entry.id] != nil || accounts.values.contains(where: { $0.choices.contains { $0.pluginID == entry.id } })
            guard known, let id = identifier(entry.id) else { continue }
            var account = accounts[id] ?? .init(id: id, name: AIProviderBrandRegistry.displayName(id: id,
                authoritativeName: entry.name == entry.id ? nil : entry.name), brand: id, status: nil, plan: nil)
            account.plugin = entry
            accounts[id] = account
        }
        return accounts.values.sorted { a, b in
            if a.isConnected != b.isConnected { return a.isConnected }
            if branded.contains(a.id) != branded.contains(b.id) { return branded.contains(a.id) }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    static func usableModels(_ response: Object, provider: String) throws -> [String] {
        guard let list = response["models"]?.array, list.count <= 20_000 else { throw WorkspaceClientError.invalidResponse }
        // Native Claude CLI is a separate provider route. Show it alongside
        // its subscription brand, never turn an Anthropic API key into a CLI login.
        let ids: Set<String> = provider == "anthropic" ? ["anthropic", "claude-cli"] : [provider]
        return Array(Set(list.compactMap { item -> String? in
            guard let row = item.object, let source = row["provider"]?.string, ids.contains(source),
                  row["available"] == .boolean(true), row["manualSelectionAllowed"] != .boolean(false),
                  let model = text(row["id"], maximum: 256) else { return nil }
            return source + "/" + model
        })).sorted()
    }

    struct Option: Identifiable, Equatable {
        let id: Int
        let label: String
        let value: JSON
    }

    struct Step: Identifiable, Equatable {
        enum Kind: String { case note, select, text, confirm, multiselect, progress, action }
        let id: String
        let kind: Kind
        let title: String?
        let message: String?
        let link: URL?
        let code: String?
        let sensitive: Bool
        let gatewayExecutes: Bool
        let options: [Option]
    }

    struct Progress: Equatable {
        let done: Bool
        let status: String?
        let step: Step?
        var answerRejected = false
        var succeeded: Bool { done && status == "done" }
    }

    /// User-clicked HTTPS provider link, never an automatic redirect or
    /// arbitrary scheme. Hostname is displayed before the browser opens.
    static func safeURL(_ value: JSON?) throws -> URL? {
        guard let value else { return nil }
        guard let raw = value.string, raw.utf8.count <= 8192, let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https", components.user == nil, components.password == nil,
              components.port == nil || components.port == 443, let host = components.host?.lowercased(),
              host.contains("."), host.split(separator: ".").last?.contains(where: { $0.isLetter }) == true,
              !host.hasSuffix(".local"), !host.hasSuffix(".localhost"), !host.hasSuffix(".internal"),
              !host.contains(":"), let url = components.url else { throw WorkspaceClientError.invalidResponse }
        return url
    }

    static func progress(_ response: Object, session: String, initial: Bool) throws -> Progress {
        guard (!initial || response["sessionId"] == .string(session)), let done = response["done"]?.boolean,
              response["sessionId"] == nil || response["sessionId"] == .string(session) else {
            throw WorkspaceClientError.invalidResponse
        }
        let status = response["status"]?.string
        if done {
            guard ["done", "cancelled", "error"].contains(status ?? ""), response["step"] == nil else { throw WorkspaceClientError.invalidResponse }
            return .init(done: true, status: status, step: nil)
        }
        if !done, status == "running", response["step"] == nil {
            return .init(done: false, status: status, step: nil)
        }
        guard status == nil || status == "running", let row = response["step"]?.object,
              let id = text(row["id"], maximum: 256), let kind = Step.Kind(rawValue: row["type"]?.string ?? "") else {
            throw WorkspaceClientError.invalidResponse
        }
        let options = row["options"]?.array ?? []
        guard options.count <= 128 else { throw WorkspaceClientError.capacityExceeded }
        let choices: [Option] = try options.enumerated().map { index, item in
            guard let option = item.object, let value = option["value"], let label = text(option["label"]),
                  value.string != nil || value.boolean != nil || value.integer != nil || value.number != nil else {
                throw WorkspaceClientError.invalidResponse
            }
            return .init(id: index, label: label, value: value)
        }
        // Messages may contain legitimate line breaks/code guidance. Limit
        // size and strip invisible control chars, never present raw RPC errors.
        func readable(_ value: JSON?) -> String? {
            guard let string = value?.string, string.utf8.count <= 4096 else { return nil }
            return string.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0) }
                .map(String.init).joined()
        }
        let link = try safeURL(row["externalUrl"])
        return .init(done: false, status: status, step: .init(id: id, kind: kind, title: readable(row["title"]),
            message: readable(row["message"]) ?? readable(row["deviceCode"]?.object?["message"]) ?? readable(row["progressMessage"]), link: link,
            code: text(row["deviceCode"]?.object?["code"], maximum: 128),
            sensitive: row["sensitive"] == .boolean(true) || link != nil, gatewayExecutes: row["executor"] == .string("gateway"),
            options: choices), answerRejected: response["error"]?.string?.isEmpty == false)
    }

    static func validAnswer(_ value: JSON?, step: Step) -> Bool {
        if step.gatewayExecutes || step.kind == .progress { return value == nil }
        switch step.kind {
        case .note, .action: return value == .null
        case .text: return value?.string.map { (!step.sensitive || !$0.isEmpty) && $0.utf8.count <= 8192 } == true
        case .confirm: return value?.boolean != nil
        case .select: return step.options.contains { $0.value == value }
        case .multiselect:
            guard let values = value?.array, values.count <= step.options.count else { return false }
            return values.allSatisfy { value in step.options.contains { $0.value == value } }
        case .progress: return value == nil
        }
    }
}

/// One explicitly selected login, tied to one host, account and wizard ID.
/// Awaiting the unstructured start task lets dismissal settle admission
/// before requesting cancellation. A refused start has no wizard to cancel.
@MainActor
final class OpenClawProviderSignInLaunch: Identifiable {
    let id = UUID().uuidString
    let service: OpenClawAdministration
    let choice: OpenClawProviderAccounts.Choice
    let reviewed: OpenClawProviderAccounts.Inventory
    private var startTask: Task<OpenClawProviderAccounts.Progress, Error>?
    private var closing = false

    init(service: OpenClawAdministration, choice: OpenClawProviderAccounts.Choice,
         reviewed: OpenClawProviderAccounts.Inventory) {
        self.service = service
        self.choice = choice
        self.reviewed = reviewed
    }

    func begin() -> Task<OpenClawProviderAccounts.Progress, Error>? {
        guard !closing, startTask == nil else { return nil }
        let task = Task { try await service.signInProvider(choice, reviewed: reviewed, session: id) }
        startTask = task
        return task
    }

    func finish() { closing = true }

    func cancelIfAdmitted() async {
        guard !closing else { return }
        closing = true
        guard let startTask, let state = try? await startTask.value, !state.done else { return }
        try? await service.cancelProviderSignIn(session: id)
    }
}

extension OpenClawAdministration {
    private var providerLoginSupported: Bool {
        secureTransport && gateway.scopes.contains("operator.admin") &&
        gateway.methods.isSuperset(of: ["models.authLogin", "wizard.next", "wizard.cancel", "models.authStatus"])
    }

    func providerAccounts(refresh: Bool = false) async throws -> OpenClawProviderAccounts.Inventory {
        try check()
        // Use Gateway's primary/shared sign-in context, not a private copy for
        // the bot whose Settings happened to open this page.
        guard let primary = try await gateway.workspace.roster(refresh: true).first(where: { $0.profile == "default" })
        else { throw WorkspaceClientError.invalidResponse }
        var params: Object = ["agentId": .string(primary.id)]
        if refresh { params["refresh"] = .boolean(true) }
        let status = try await request("models.authStatus", params)
        if refresh { gateway.invalidateModelCatalog() }
        let plugins = gateway.methods.contains("plugins.list") ? try? await pluginInventory() : nil
        return .init(agent: primary.id, socket: gateway.connectID,
            accounts: try OpenClawProviderAccounts.project(status, plugins: plugins?.entries ?? []),
            canLogin: providerLoginSupported, canSaveKey: secureTransport && capabilities.contains(.keysEdit), plugins: plugins)
    }

    func signInProvider(_ choice: OpenClawProviderAccounts.Choice, reviewed: OpenClawProviderAccounts.Inventory,
                        session: String) async throws -> OpenClawProviderAccounts.Progress {
        try check()
        let now = try await providerAccounts()
        guard UUID(uuidString: session) != nil, providerLoginSupported, reviewed.socket == gateway.connectID,
              reviewed.agent == now.agent, now.accounts.contains(where: { $0.id == choice.provider && $0.choices.contains(choice) }) else {
            throw WorkspaceClientError.conflict
        }
        // Omit selectModel: connect the account without changing any existing
        // bot defaults or selecting a potentially billed model.
        let value: JSON
        do {
            value = try await gateway.call("models.authLogin", ["sessionId": .string(session),
                "authChoice": .string(choice.id), "agentId": .string(now.agent)])
        } catch DirectHermesError.rpcRejected(_, let refusal) {
            // An authoritative admission refusal did not create our wizard.
            // Never replay or cancel another owner's in-progress setup.
            if refusal.text == "OpenClaw setup is already in progress; try again when it finishes." {
                throw OpenClawProviderAccounts.LoginStartError.setupBusy
            }
            throw OpenClawProviderAccounts.LoginStartError.notAdmitted
        } catch {
            throw WorkspaceClientError.outcomeUnknown
        }
        try check()
        guard let reply = value.object else { throw WorkspaceClientError.outcomeUnknown }
        return try OpenClawProviderAccounts.progress(reply, session: session, initial: true)
    }

    func advanceProviderSignIn(session: String, step: OpenClawProviderAccounts.Step?, answer: JSON?,
                               browserLink: URL? = nil) async throws -> OpenClawProviderAccounts.Progress {
        guard UUID(uuidString: session) != nil, providerLoginSupported,
              step.map({ OpenClawProviderAccounts.validAnswer(answer, step: $0) }) ?? (answer == nil) else {
            throw WorkspaceClientError.invalidRequest
        }
        var submitted = answer
        if let step, step.kind == .text, let value = answer?.string,
           let authorization = step.link ?? (step.sensitive ? browserLink : nil),
           OpenClawProviderAccounts.BrowserReturn.advertisesCallback(authorization) {
            guard let handoff = OpenClawProviderAccounts.BrowserReturn(authorization), handoff.validates(value)
            else { throw WorkspaceClientError.invalidRequest }
            submitted = .string(value.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        var params: Object = ["sessionId": .string(session)]
        if let step, let submitted { params["answer"] = .object(["stepId": .string(step.id), "value": submitted]) }
        let reply = try await request("wizard.next", params, mutation: true)
        let progress = try OpenClawProviderAccounts.progress(reply, session: session, initial: false)
        if progress.done { gateway.invalidateModelCatalog() }
        return progress
    }

    func cancelProviderSignIn(session: String) async throws {
        guard UUID(uuidString: session) != nil, providerLoginSupported else { throw WorkspaceClientError.invalidRequest }
        defer { gateway.invalidateModelCatalog() }
        _ = try await request("wizard.cancel", ["sessionId": .string(session)], mutation: true)
    }

    func saveProviderKey(_ provider: String, secret: String, reviewed: OpenClawProviderAccounts.Inventory) async throws {
        try begin(.keysEdit)
        defer { end() }
        let now = try await providerAccounts()
        guard reviewed.socket == now.socket, reviewed.agent == now.agent, now.canSaveKey,
              Self.validSecret(secret), now.accounts.contains(where: { $0.id == provider && $0.canAddKey }) else {
            throw WorkspaceClientError.conflict
        }
        defer { gateway.invalidateModelCatalog() }
        let receipt = try await request("models.authSetApiKey", ["agentId": .string(now.agent), "provider": .string(provider),
            "profileId": .string(provider + ":bighelp"), "apiKey": .string(secret)], mutation: true)
        guard receipt["provider"] == .string(provider), receipt["profileId"] == .string(provider + ":bighelp") else {
            throw WorkspaceClientError.outcomeUnknown
        }
    }

    /// Explicitly chosen official provider package: stage disabled, then use
    /// the native activation which adds only this entry to any existing
    /// plugin allowlist. Never override an explicit deny, install warning, or
    /// unexpected capability review. No raw config writes.
    func prepareProviderPlugin(_ target: OpenClawPlugins.Entry, from reviewed: OpenClawPlugins.Inventory) async throws -> Bool {
        guard target.category == "provider" || target.category == "model-provider" else { throw WorkspaceClientError.invalidRequest }
        return try await prepareOfficialCatalogPlugin(target, from: reviewed)
    }

    func prepareOfficialCatalogPlugin(_ target: OpenClawPlugins.Entry, from reviewed: OpenClawPlugins.Inventory) async throws -> Bool {
        try begin(.configEdit)
        defer { end() }
        guard secureTransport, reviewed.socket == gateway.connectID, reviewed.canChange,
              target.origin == "bundled" || target.officialInstall else { throw WorkspaceClientError.invalidRequest }

        func policyAllows() async throws {
            let configuration = try await request("config.get", [:])
            guard configuration["valid"] == .boolean(true), let source = configuration["sourceConfig"]?.object else {
                throw WorkspaceClientError.invalidResponse
            }
            guard source["plugins"] == nil || source["plugins"]?.object != nil else { throw WorkspaceClientError.invalidResponse }
            let policy = source["plugins"]?.object ?? [:]
            guard policy["deny"] == nil || (policy["deny"]?.array?.allSatisfy { $0.string != nil } == true) else {
                throw WorkspaceClientError.invalidResponse
            }
            if policy["enabled"] == .boolean(false) ||
                (policy["deny"]?.array ?? []).contains(.string(target.id)) {
                throw WorkspaceClientError.unavailable(.policyRestricted)
            }
        }

        func lifecycle(_ method: String, _ params: Object, expectedInstalled: Bool) async throws -> Object {
            for _ in 0..<60 {
                try await policyAllows()
                let inventory = try await pluginInventory()
                guard inventory.canChange, gateway.methods.contains(method),
                      let row = inventory.entries.first(where: { $0.id == target.id }),
                      row.installed == expectedInstalled, !row.enabled else { throw WorkspaceClientError.conflict }
                try check()
                do {
                    let response = try await gateway.call(method, params)
                    try check()
                    guard let reply = response.object else { throw WorkspaceClientError.outcomeUnknown }
                    return reply
                } catch {
                    guard let delay = HermesRefusalMessage.refusal(in: error)?.unacceptedMutationRetryMilliseconds else {
                        throw WorkspaceClientError.outcomeUnknown
                    }
                    try await Task.sleep(for: .milliseconds(max(1_000, delay)))
                }
            }
            throw WorkspaceClientError.conflict
        }

        var current = try await pluginInventory()
        guard current.canChange, current.generation == reviewed.generation,
              current.entries.contains(target) else { throw WorkspaceClientError.conflict }
        try await policyAllows()
        var restart = false
        if !target.installed {
            guard target.officialInstall else { throw WorkspaceClientError.invalidRequest }
            let receipt = try await lifecycle("plugins.install", ["source": .string("official"),
                "pluginId": .string(target.id), "enable": .boolean(false)], expectedInstalled: false)
            guard receipt["ok"] == .boolean(true), receipt["plugin"]?.object?["id"] == .string(target.id),
                  receipt["plugin"]?.object?["enabled"] == .boolean(false) else { throw WorkspaceClientError.outcomeUnknown }
            restart = receipt["restartRequired"] == .boolean(true)
            current = try await pluginInventory()
        }
        try await policyAllows()
        guard current.canChange, let installed = current.entries.first(where: {
            $0.id == target.id && $0.installed
        }), installed.package == target.package else {
            throw WorkspaceClientError.conflict
        }
        if !installed.enabled {
            // Default native CLI/UI policy appends only the selected provider
            // to an existing allowlist; do not supply any capability override.
            let receipt = try await lifecycle("plugins.setEnabled", ["pluginId": .string(installed.id),
                "enabled": .boolean(true)], expectedInstalled: true)
            guard receipt["ok"] == .boolean(true), receipt["plugin"]?.object?["id"] == .string(installed.id),
                  receipt["plugin"]?.object?["enabled"] == .boolean(true) else { throw WorkspaceClientError.outcomeUnknown }
            restart = restart || receipt["restartRequired"] == .boolean(true)
        }
        let readback = try await pluginInventory()
        guard readback.entries.contains(where: { $0.id == target.id && $0.installed && $0.enabled }) else {
            throw WorkspaceClientError.outcomeUnknown
        }
        gateway.invalidateModelCatalog()
        return restart
    }

    /// Ask the Gateway for the real selectable catalogue per bot. A restricted
    /// bot may not inherit the account; don't copy secrets or relax its policy.
    func providerModels(_ provider: String, refresh: Bool = false) async throws -> [OpenClawProviderAccounts.BotModels] {
        guard OpenClawProviderAccounts.identifier(provider) != nil else { throw WorkspaceClientError.invalidRequest }
        let agents = try await gateway.workspace.roster(refresh: true)
        var result = [OpenClawProviderAccounts.BotModels]()
        for agent in agents {
            try check()
            let response = try? await request("models.list", ["agentId": .string(agent.id), "includeDetails": .boolean(true),
                "view": .string("default"), "refresh": .boolean(refresh)])
            let entries = response.flatMap { try? OpenClawProviderAccounts.usableModels($0, provider: provider) }
            let name = OpenClawProviderAccounts.text(agent.row["name"]) ?? agent.id
            result.append(.init(id: agent.id, name: name, models: entries ?? [], verified: entries != nil && response.map { OpenClawProviderAccounts.catalogIsComplete($0, provider: provider) } == true))
        }
        try check()
        return result
    }
}

extension OpenClawProviderAccounts {
    /// A provider's authorization URL may advertise a loopback callback and
    /// state. For a cross-device browser handoff, only accept a redirect or
    /// code#state for that exact wizard attempt. The Gateway still owns PKCE
    /// and the exchange. Opaque provider links use the native wizard's own
    /// binding; Bighelp does not construct a callback for them.
    struct BrowserReturn: Equatable {
        static func advertisesCallback(_ link: URL) -> Bool {
            let keys = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name) ?? []
            return keys.contains("redirect_uri")
        }

        let target: URLComponents
        let state: String
        var loopback: Bool {
            ["localhost", "127.0.0.1", "::1", "[::1]"].contains(target.host?.lowercased() ?? "")
        }

        init?(_ authorization: URL) {
            guard let items = URLComponents(url: authorization, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
            let redirects = items.filter { $0.name == "redirect_uri" }, states = items.filter { $0.name == "state" }
            guard redirects.count == 1, states.count == 1,
                  let redirect = redirects.first?.value, let state = states.first?.value,
                  !state.isEmpty, state.utf8.count <= 4096,
                  let target = URLComponents(string: redirect), let scheme = target.scheme?.lowercased(),
                  let host = target.host, !host.isEmpty, target.user == nil, target.password == nil,
                  target.fragment == nil, target.query == nil,
                  scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())) else { return nil }
            self.target = target
            self.state = state
        }

        func validates(_ raw: String) -> Bool {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...8192).contains(value.utf8.count),
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
            if let callback = URLComponents(string: value), callback.scheme != nil {
                let items = callback.queryItems ?? []
                let codes = items.filter { $0.name == "code" }, states = items.filter { $0.name == "state" }
                let port: (URLComponents) -> Int? = { $0.port ?? ($0.scheme?.lowercased() == "https" ? 443 : 80) }
                return callback.scheme?.lowercased() == target.scheme?.lowercased() &&
                    callback.host?.lowercased() == target.host?.lowercased() && port(callback) == port(target) &&
                    callback.percentEncodedPath == target.percentEncodedPath && callback.user == nil && callback.password == nil &&
                    callback.fragment == nil && !items.contains(where: { $0.name == "error" }) && codes.count == 1 &&
                    codes[0].value.map { !$0.isEmpty && $0.utf8.count <= 4096 &&
                        !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) } == true &&
                    items.filter { $0.name == "iss" }.count <= 1 && states.count == 1 && states[0].value == state
            }
            let pieces = value.split(separator: "#", omittingEmptySubsequences: false)
            return pieces.count == 2 && !pieces[0].isEmpty && String(pieces[1]) == state
        }
    }
}

extension OpenClawAdministration {
    /// Open the existing stock Control UI terminal in an external browser.
    /// The user authenticates with the Gateway separately and interacts
    /// directly with the unmodified Claude Code CLI. Never pass credentials,
    /// open a terminal on the user's behalf, or intercept its input/output.
    var claudeCodeTerminalURL: URL? {
        guard active, secureTransport, gateway.scopes.contains("operator.admin"),
              gateway.methods.contains("terminal.open"), let baseURL,
              let components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              components.scheme == "https" || components.scheme == "http", components.host != nil else { return nil }
        return baseURL.appendingPathComponent("terminal", isDirectory: false)
    }
}
