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
                category: row["category"]?.string ?? row["kind"]?.string, installed: installed, enabled: enabled,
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
