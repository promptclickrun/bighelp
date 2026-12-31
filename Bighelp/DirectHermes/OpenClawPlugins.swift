import CryptoKit
import Foundation

/// The Gateway's inventory contains both installed packages and official
/// install suggestions. No remote registry lookup is needed to display it.
enum OpenClawPlugins {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    struct Entry: Identifiable, Equatable {
        let id: String
        let name: String
        let description: String
        let origin: String
        let package: String?
        let version: String?
        let category: String?
        let installed: Bool
        let enabled: Bool
        let failed: Bool
        let removable: Bool
        let officialInstall: Bool
        let catalogID: String?

        var status: String {
            if !installed { return "Available" }
            if failed { return "Error" }
            return enabled ? "Enabled" : "Disabled"
        }

        var runtimeStatus: String { enabled ? (failed ? "inactive" : "enabled") : "disabled" }

        var summary: JSON {
            .object(["key": .string(id), "name": .string(name), "enabled": .boolean(enabled),
                     "runtime_status": .string(runtimeStatus), "status": .string(status),
                     "source": .string(origin), "description": .string(description), "version": .string(version ?? ""),
                     "can_remove": .boolean(false), "can_update_git": .boolean(false), "auth_required": .boolean(false)])
        }
    }

    struct Inventory {
        let socket: String
        let entries: [Entry]
        let canChange: Bool
        let generation: Int?

        func actions(_ plugin: Entry, methods: Set<String>) -> [Change] {
            guard canChange, entries.contains(plugin) else { return [] }
            var actions = [Change]()
            if plugin.installed {
                actions.append(plugin.enabled ? .disable : .enable)
                if plugin.removable { actions.append(.remove) }
            } else if plugin.officialInstall {
                actions.append(.install)
            }
            return actions.filter { methods.contains($0.method) }
        }
    }

    enum Change {
        case enable, disable, install, remove

        var method: String {
            switch self {
            case .enable, .disable: "plugins.setEnabled"
            case .install: "plugins.install"
            case .remove: "plugins.uninstall"
            }
        }
    }

    struct Details {
        let tools: [String]
        let providers: [String]
        let channels: [String]
        let conversationAccess: Bool?
        let promptInjection: Bool?

        init(_ response: Object) {
            let capabilities = response["overview"]?.object?["capabilities"]?.object
            func names(_ value: JSON?) -> [String] {
                Array(Set((value?.array ?? []).prefix(256).compactMap(\.string))).sorted()
            }
            tools = names(capabilities?["contracts"]?.object?["tools"])
            providers = names(capabilities?["providers"])
            channels = names(capabilities?["channels"])
            let hooks = response["grants"]?.object?["hooks"]?.object
            conversationAccess = hooks?["allowConversationAccess"]?.object?["effective"]?.boolean
            promptInjection = hooks?["allowPromptInjection"]?.object?["effective"]?.boolean
        }
    }

    @MainActor static func entries(_ response: Object) throws -> [Entry] {
        let rows = try OpenClawWorkspace.rows(response["plugins"])
        guard rows.count <= 4096 else { throw WorkspaceClientError.capacityExceeded }
        var seen = Set<String>()
        return try rows.map { row in
            guard let id = row["id"]?.string, !id.isEmpty, id.utf8.count <= 256,
                  !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  seen.insert(id).inserted, let installed = row["installed"]?.boolean,
                  let enabled = row["enabled"]?.boolean else { throw WorkspaceClientError.invalidResponse }
            let install = row["install"]?.object
            let origin = row["origin"]?.string ?? "OpenClaw"
            let runtime = row["runtime"]?.object?["state"]?.string
            return Entry(id: id, name: row["name"]?.string ?? id, description: row["description"]?.string ?? "",
                origin: origin, package: row["packageName"]?.string, version: row["version"]?.string,
                category: row["category"]?.string ?? row["kind"]?.string ??
                    (row["kind"]?.array?.contains(.string("provider")) == true ? "provider" : nil), installed: installed, enabled: enabled,
                failed: row["state"] == .string("error") || runtime == "error" || runtime == "failed",
                removable: origin != "bundled" && row["removable"] == .boolean(true),
                officialInstall: origin == "official" && install?["source"] == .string("official") &&
                    install?["pluginId"] == .string(id), catalogID: row["catalogId"]?.string)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

extension OpenClawAdministration {
    func pluginInventory() async throws -> OpenClawPlugins.Inventory {
        let response = try await request("plugins.list", [:])
        return try .init(socket: gateway.connectID, entries: OpenClawPlugins.entries(response),
            canChange: gateway.scopes.contains("operator.admin") && response["mutationAllowed"] == .boolean(true),
            generation: response["generation"]?.integer)
    }

    func inspectPlugin(_ plugin: OpenClawPlugins.Entry) async throws -> OpenClawPlugins.Details {
        let response = try await request("plugins.inspect", ["pluginId": .string(plugin.id)])
        guard response["ok"] == .boolean(true), response["plugin"]?.object?["id"] == .string(plugin.id) else {
            throw WorkspaceClientError.invalidResponse
        }
        return .init(response)
    }

    /// Recheck the reviewed package, policy and socket before changing host-wide
    /// state. Never supply capability consent or override a Gateway policy warning.
    func changePlugin(_ plugin: OpenClawPlugins.Entry, action: OpenClawPlugins.Change,
                      from reviewed: OpenClawPlugins.Inventory) async throws -> (OpenClawPlugins.Inventory, Bool) {
        try check()
        guard reviewed.socket == gateway.connectID,
              reviewed.actions(plugin, methods: gateway.methods).contains(action) else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        let before = try await pluginInventory()
        guard reviewed.generation == before.generation,
              before.actions(plugin, methods: gateway.methods).contains(action) else { throw WorkspaceClientError.conflict }
        var params: Object = ["pluginId": .string(plugin.id)]
        switch action {
        case .enable, .disable:
            params["enabled"] = .boolean(action == .enable)
            params["allowlistPolicy"] = .string("preserve")
        case .install:
            params["source"] = .string("official")
        case .remove:
            params["exactOnly"] = .boolean(true)
        }
        let receipt = try await request(action.method, params, mutation: true)
        let id = action == .remove ? receipt["pluginId"] : receipt["plugin"]?.object?["id"]
        guard receipt["ok"] == .boolean(true), id == .string(plugin.id),
              let after = try? await pluginInventory() else { throw WorkspaceClientError.outcomeUnknown }
        let current = after.entries.first { $0.id == plugin.id }
        switch action {
        case .enable, .disable:
            guard current?.installed == true, current?.enabled == (action == .enable) else {
                throw WorkspaceClientError.outcomeUnknown
            }
        case .install:
            guard current?.installed == true else { throw WorkspaceClientError.outcomeUnknown }
        case .remove:
            guard current?.installed != true else { throw WorkspaceClientError.outcomeUnknown }
        }
        return (after, receipt["restartRequired"] == .boolean(true))
    }
}

// The app's own plugin is not an OpenClaw official-catalog entry. It is a
// third-party package from our repository, installed by the same Gateway RPC.
@MainActor
enum OpenClawBighelpSetup {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]
    static let id = "bighelp"
    static let package = "@bighelp/openclaw"
    static let source = "git:https://github.com/promptclickrun/bighelp.git@main"
    static let methods: Set<String> = ["plugins.list", "plugins.inspect", "plugins.install", "plugins.setEnabled", "config.get", "config.patch"]

    // Capability names are a permission contract, not a package-version pin.
    // A later release with the same (or a narrower) declaration is accepted;
    // new capabilities require an explicit separate review.
    static let reviewedTools: Set<String> = [
        "bighelp_render_summary", "bighelp_render_metrics", "bighelp_render_list", "bighelp_render_timeline",
        "bighelp_board", "bighelp_people", "bighelp_send_notification", "bighelp_render_weather_forecast",
        "bighelp_render_sports_game", "bighelp_render_stock_quote", "bighelp_render_chart", "bighelp_render_dashboard",
        "bighelp_render_form", "bighelp_render_checklist", "bighelp_render_selection", "bighelp_render_automation",
        "bighelp_render_card", "bighelp_await_form_response", "bighelp_search_card_templates", "bighelp_get_card_template",
        "bighelp_render_card_template", "bighelp_save_ui_template", "iphone_health", "iphone_calendar",
        "iphone_reminders", "iphone_location", "iphone_appearance", "iphone_contacts",
        "iphone_photos", "iphone_geofences", "iphone_alarms", "iphone_music",
        "iphone_focus", "iphone_shortcuts", "iphone_navigation", "bighelp_show_app",
        "bighelp_update_app_data", "bighelp_draft_contact", "bighelp_draft_event", "bighelp_offer_photo_action",
        "bighelp_templates_search", "bighelp_templates_get", "bighelp_templates_fill"
    ]

    // Stock OpenClaw's computeDeclaredSurfaceHash uses this group order and
    // sorted ASCII values. Hash only the capabilities shown by the app. Never
    // echo a token from an install refusal, which need not include a declaration.
    static let access = ["conversationAccess: read", "gatewayMethodDispatch: authenticated-request"]
    static let skill = "openclaw/skills"

    static func installParameters() throws -> Object {
        let groups: [(String, [String])] = [
            ("channels", []), ("providers", []), ("tools", reviewedTools.sorted()),
            ("contracts", (access + reviewedTools.map { "tools: " + $0 }).sorted()),
            ("hooks", []), ("mcpServers", []), ("cliCommands", []), ("cliBackends", []),
            ("skills", [skill]), ("dangerousConfigFlags", [])
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let fields = try groups.map { key, values in
            let array = String(decoding: try encoder.encode(values), as: UTF8.self)
            return "\"\(key)\":" + array
        }
        let canonical = "{" + fields.joined(separator: ",") + "}"
        let digest = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        return ["source": .string("git"), "spec": .string(source), "enable": .boolean(false),
                "acknowledgeCapabilities": .object(["reviewToken": .string(digest)])]
    }

    static func reviewedSurface(_ response: Object) throws -> String? {
        guard response["ok"] == .boolean(true), response["plugin"]?.object?["id"] == .string(id),
              response["plugin"]?.object?["installed"] == .boolean(true),
              response["declaredSurfaceStatus"] == nil, let declared = response["declared"]?.object else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        let keys: Set<String> = ["channels", "providers", "tools", "contracts", "hooks", "mcpServers",
                                 "cliCommands", "cliBackends", "skills", "dangerousConfigFlags"]
        guard Set(declared.keys) == keys else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        func names(_ key: String) throws -> Set<String> {
            guard let array = declared[key]?.array, array.count <= 256 else { throw WorkspaceClientError.invalidResponse }
            let strings = array.compactMap(\.string)
            guard strings.count == array.count, strings.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 }),
                  Set(strings).count == strings.count else { throw WorkspaceClientError.invalidResponse }
            return Set(strings)
        }
        let tools = try names("tools")
        let contracts = try names("contracts")
        let allowedContracts = Set(access)
            .union(reviewedTools.map { "tools: " + $0 })
        guard !tools.isEmpty, tools.isSubset(of: reviewedTools), contracts.isSubset(of: allowedContracts),
              contracts.contains("conversationAccess: read"), contracts.contains("gatewayMethodDispatch: authenticated-request"),
              try names("skills").isSubset(of: ["skills", skill]) else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        for key in keys.subtracting(["tools", "contracts", "skills"]) {
            guard try names(key).isEmpty else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        }
        guard let value = response["reviewToken"] else { return nil }
        guard let token = value.string, token.utf8.count == 64,
              token.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw WorkspaceClientError.invalidResponse }
        return token
    }

    struct Plan: Equatable {
        var patch: Object
        var retainedRestrictions: Bool
        var blocked: Bool
    }

    struct Review: Equatable, Identifiable {
        var id: String { socket }
        let socket: String
        let generation: Int?
        let hash: String
        let installed: Bool
        let enabled: Bool
        let canChange: Bool
        let plan: Plan
        var needsChange: Bool { !installed || !enabled || !plan.patch.isEmpty }
    }

    // Only arrays already present are extended. Never introduce tools.allow
    // or plugins.allow on an otherwise unrestricted Gateway: that would silently
    // disable every tool/plugin not on our list. Never remove an explicit deny.
    static func plan(_ source: Object) throws -> Plan {
        func object(_ value: JSON?) throws -> Object {
            guard let value else { return [:] }
            guard let result = value.object else { throw WorkspaceClientError.invalidResponse }
            return result
        }
        func names(_ value: JSON?) throws -> [String] {
            guard let value else { return [] }
            guard let array = value.array, array.count <= 2048 else { throw WorkspaceClientError.invalidResponse }
            return try array.map {
                guard let name = $0.string, !name.isEmpty, name.utf8.count <= 256,
                      name != "__OPENCLAW_REDACTED__" else { throw WorkspaceClientError.invalidResponse }
                return name
            }
        }
        func appended(_ list: [String]) -> JSON { .array((list + [id]).map(JSON.string)) }
        func has(_ list: [String]) -> Bool { list.contains { [id, "group:plugins"].contains($0.lowercased()) } }
        // Denies of the plugin group, its ID, or an individual Bighelp tool
        // remain in force; provider/sandbox/subagent-specific policy is not edited.
        func hasRestriction(_ list: [String]) -> Bool {
            list.contains { name in
                let lower = name.lowercased()
                return lower == "*" || lower == "group:plugins" || lower.contains("bighelp") ||
                    lower.contains("iphone") || lower.contains("*")
            }
        }
        var limited = false
        func toolPatch(_ tools: Object, inherits: Bool) throws -> Object {
            let denies = try names(tools["deny"])
            limited = limited || hasRestriction(denies) || tools["byProvider"] != nil ||
                tools["sandbox"] != nil || tools["subagents"] != nil
            if tools["allow"] != nil {
                let allow = try names(tools["allow"])
                // Keep wildcard/group grants and add an explicit Bighelp grant if needed.
                if has(allow) { return [:] }
                return ["allow": appended(allow)]
            }
            let also = try names(tools["alsoAllow"])
            if has(also) || (inherits && tools["alsoAllow"] == nil && tools["profile"] == nil) { return [:] }
            return ["alsoAllow": appended(also)]
        }

        let plugins = try object(source["plugins"])
        let gateway = try object(source["gateway"])
        let auth = try object(gateway["auth"])
        let denied = try names(plugins["deny"])
        let disabled = plugins["enabled"] == .boolean(false) || denied.contains(id) ||
            (auth["mode"]?.string != nil && auth["mode"]?.string != "token")
        var patch: Object = [:]
        var pluginPatch: Object = [:]
        let entries = try object(plugins["entries"])
        let bighelp = try object(entries[id])
        let hooks = try object(bighelp["hooks"])
        if hooks["allowConversationAccess"] != .boolean(true) {
            pluginPatch["entries"] = .object([id: .object(["hooks": .object(["allowConversationAccess": .boolean(true)])])])
        }
        // An already-restrictive plugin allowlist is extended with Bighelp alone.
        // Missing / empty means unrestricted and must stay that way.
        let allow = try names(plugins["allow"])
        if !allow.isEmpty, !allow.contains(id) { pluginPatch["allow"] = appended(allow) }
        if !pluginPatch.isEmpty { patch["plugins"] = .object(pluginPatch) }
        let global = try toolPatch(object(source["tools"]), inherits: false)
        if !global.isEmpty { patch["tools"] = .object(global) }

        let agents = try object(source["agents"])
        let agentEntries = try object(agents["entries"])
        guard agentEntries.count <= 128 else { throw WorkspaceClientError.capacityExceeded }
        var agentPatch: Object = [:]
        for (name, row) in agentEntries {
            guard OpenClawAdministration.validName(name, max: 64),
                  !["constructor", "prototype", "__proto__"].contains(name) else { throw WorkspaceClientError.invalidResponse }
            let agent = try object(row)
            let change = try toolPatch(object(agent["tools"]), inherits: true)
            if !change.isEmpty { agentPatch[name] = .object(["tools": .object(change)]) }
        }
        if !agentPatch.isEmpty { patch["agents"] = .object(["entries": .object(agentPatch)]) }
        return Plan(patch: patch, retainedRestrictions: limited, blocked: disabled)
    }
}

extension OpenClawAdministration {
    /// An administrator's review is bound to this particular Gateway, its
    /// current plugin inventory and its config revision. No secrets leave here.
    func bighelpSetupReview() async throws -> OpenClawBighelpSetup.Review {
        try check()
        let inventory = try await pluginInventory()
        let response = try await request("config.get", [:])
        guard response["valid"] == .boolean(true), let hash = response["hash"]?.string,
              !hash.isEmpty, hash.utf8.count <= 200, let source = response["sourceConfig"]?.object,
              response["applyFailed"] != .boolean(true) else { throw WorkspaceClientError.invalidResponse }
        let entry = inventory.entries.first { $0.id == OpenClawBighelpSetup.id && $0.installed }
        // The fixed package identity is the one the app supplies. Do not
        // automatically grant a different package with a coincidentally matching ID.
        if let entry, entry.package != OpenClawBighelpSetup.package && entry.package != nil {
            throw WorkspaceClientError.conflict
        }
        let plan = try OpenClawBighelpSetup.plan(source)
        return .init(socket: inventory.socket, generation: inventory.generation, hash: hash,
                     installed: entry != nil, enabled: entry?.enabled == true, canChange: inventory.canChange &&
                     gateway.methods.isSuperset(of: OpenClawBighelpSetup.methods), plan: plan)
    }

    /// The native lifecycle lease can briefly outlive the install receipt.
    /// Retry only the Gateway's explicit mutationAccepted:false refusal. A
    /// timeout/disconnect/other refusal never causes a second mutation.
    private func bighelpLifecycle(_ method: String, installing: Bool, review: OpenClawBighelpSetup.Review) async throws -> Object {
        let id = OpenClawBighelpSetup.id
        for _ in 0..<60 {
            let state = try await bighelpSetupReview()
            guard state == review, state.canChange, !state.plan.blocked, !state.enabled, state.installed != installing
            else { throw WorkspaceClientError.conflict }
            var parameters: Object
            if installing {
                // Staging disabled prevents the install operation from
                // clearing an existing (or newly added) deny entry.
                parameters = try OpenClawBighelpSetup.installParameters()
            } else {
                let inspection = try await request("plugins.inspect", ["pluginId": .string(id)])
                let token = try OpenClawBighelpSetup.reviewedSurface(inspection)
                parameters = ["pluginId": .string(id), "enabled": .boolean(true)]
                if let token { parameters["acknowledgeCapabilities"] = .object(["reviewToken": .string(token)]) }
            }
            try check()
            do {
                let value = try await gateway.call(method, parameters)
                try check()
                guard let result = value.object else { throw WorkspaceClientError.outcomeUnknown }
                return result
            } catch {
                guard let delay = HermesRefusalMessage.refusal(in: error)?.unacceptedMutationRetryMilliseconds else {
                    throw WorkspaceClientError.outcomeUnknown
                }
                try await Task.sleep(for: .milliseconds(max(1_000, delay)))
                // Re-check the inventory, config, and reviewed surface on
                // the same authenticated connection before another attempt.
            }
        }
        throw WorkspaceClientError.conflict
    }

    /// One reviewed action; the Gateway still owns installation/activation and
    /// every policy check. Verify the actual result, never resend an unknown write.
    func installAndEnableBighelp(review: OpenClawBighelpSetup.Review) async throws {
        try begin(.configEdit)
        defer { end() }
        guard review.socket == gateway.connectID, review.canChange, !review.plan.blocked,
              try await bighelpSetupReview() == review else { throw WorkspaceClientError.conflict }
        let id = OpenClawBighelpSetup.id
        var requiresRestart = false
        if !review.installed {
            let receipt = try await bighelpLifecycle("plugins.install", installing: true, review: review)
            guard receipt["ok"] == .boolean(true), receipt["plugin"]?.object?["id"] == .string(id)
            else { throw WorkspaceClientError.outcomeUnknown }
            requiresRestart = receipt["restartRequired"] == .boolean(true)
        }
        var state = try await bighelpSetupReview()
        guard state.installed, !state.plan.blocked, state.canChange else { throw WorkspaceClientError.outcomeUnknown }
        if !state.enabled {
            let receipt = try await bighelpLifecycle("plugins.setEnabled", installing: false, review: state)
            guard receipt["ok"] == .boolean(true), receipt["plugin"]?.object?["id"] == .string(id)
            else { throw WorkspaceClientError.outcomeUnknown }
            requiresRestart = requiresRestart || receipt["restartRequired"] == .boolean(true)
            state = try await bighelpSetupReview()
            guard state.enabled, !state.plan.blocked else { throw WorkspaceClientError.outcomeUnknown }
        }
        // Verify the actually installed declaration before granting this
        // plugin access to conversations or tools, even if already enabled.
        let installedDetails = try await request("plugins.inspect", ["pluginId": .string(id)])
        _ = try OpenClawBighelpSetup.reviewedSurface(installedDetails)
        var restartPending = false
        if !state.plan.patch.isEmpty {
            let encoded = try JSONEncoder().encode(state.plan.patch)
            guard encoded.count < 512 * 1024 else { throw WorkspaceClientError.capacityExceeded }
            let receipt = try await request("config.patch", ["baseHash": .string(state.hash), "response": .string("summary"),
                "raw": .string(String(decoding: encoded, as: UTF8.self))], mutation: true)
            guard receipt["ok"] == .boolean(true) else { throw WorkspaceClientError.outcomeUnknown }
            restartPending = receipt["restartPending"] == .boolean(true)
        }
        // config.patch may schedule a restart. Read back rather than assume the
        // receipt is the applied configuration; the host page also checks the
        // authenticated companion context on each connection.
        let after = try await bighelpSetupReview()
        guard after.installed, after.enabled, after.plan.patch.isEmpty, !after.plan.blocked
        else { throw WorkspaceClientError.outcomeUnknown }
        // The one confirmation explicitly includes any required Gateway
        // restart. Never duplicate a restart already scheduled by config.patch.
        if requiresRestart && !restartPending { try await restartGateway() }
    }
}
