import Foundation

extension OpenClawAdministration {
    struct Subscription: Identifiable, Equatable {
        let id: String
        let revision: String
        let name: String
        let enabled: Bool
        let events: [String]
        let delivery: String
        let target: String
        let only: Bool
        let status: String?
        let output: String?
        let agent: String
        let socket: String
    }

    struct Draft {
        var name = ""
        var description = ""
        var events = ""
        var prompt = ""
        var skills = ""
        var delivery = "log"
        var target = ""
        var only = false
    }

    struct Receipt: Identifiable {
        let id: String
        let secret: String
    }

    var supportsSubscriptions: Bool {
        gateway.methods.contains("bighelp.subscriptions") && gateway.scopes.contains("operator.admin")
    }

    func address(_ id: String) -> String {
        let path = "bighelp/events/" + id
        return baseURL?.appendingPathComponent(path).absoluteString ?? "/" + path
    }

    func subscriptions() async throws -> [Subscription] {
        guard supportsSubscriptions else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        let agent = try await agentID()
        let result = try await request("bighelp.subscriptions", ["agentId": .string(agent), "action": .string("list")])
        let rows = try OpenClawWorkspace.rows(result["subscriptions"])
        guard result["agentId"] == .string(agent), rows.count <= 100 else { throw WorkspaceClientError.invalidResponse }
        var ids = Set<String>()
        return try rows.map { row in
            guard let id = row["id"]?.string, UUID(uuidString: id) != nil, ids.insert(id).inserted,
                  let revision = row["revision"]?.string, UUID(uuidString: revision) != nil,
                  let name = row["name"]?.string, Self.validName(name, max: 64),
                  let delivery = row["delivery"]?.string, let enabled = row["enabled"]?.boolean,
                  let only = row["deliverOnly"]?.boolean, let target = row["target"]?.string,
                  let events = row["events"]?.array, events.count <= 100 else { throw WorkspaceClientError.invalidResponse }
            let last = row["last"]?.object
            return Subscription(id: id, revision: revision, name: name, enabled: enabled,
                events: events.compactMap(\.string), delivery: delivery, target: target, only: only,
                status: last?["status"]?.string, output: last?["output"]?.string.map { HermesLogRedactor.redact(String($0.prefix(4096))) },
                agent: agent, socket: gateway.connectID)
        }
    }

    func createSubscription(_ draft: Draft) async throws -> Receipt {
        try begin(.webhooksEdit)
        defer { end() }
        guard supportsSubscriptions, Self.validName(draft.name, max: 64), draft.name == draft.name.lowercased(),
              !draft.only || draft.delivery != "log" else { throw WorkspaceClientError.invalidRequest }
        func list(_ text: String) -> JSON {
            .array(text.split(separator: ",").map { .string($0.trimmingCharacters(in: .whitespaces)) })
        }
        let agent = try await agentID()
        let params: Object = [
            "agentId": .string(agent), "action": .string("create"), "name": .string(draft.name),
            "description": .string(draft.description), "events": list(draft.events),
            "prompt": .string(draft.only ? "" : draft.prompt), "skills": list(draft.only ? "" : draft.skills),
            "delivery": .string(draft.delivery), "deliverOnly": .boolean(draft.only),
            "target": .string(draft.delivery == "log" ? "" : draft.target)
        ]
        let result = try await request("bighelp.subscriptions", params, mutation: true)
        guard result["agentId"] == .string(agent), let id = result["id"]?.string, UUID(uuidString: id) != nil,
              let secret = result["secret"]?.string, Self.validSecret(secret), secret.utf8.count == 43 else {
            throw WorkspaceClientError.outcomeUnknown
        }
        return Receipt(id: id, secret: secret)
    }

    func updateSubscription(_ item: Subscription, enabled: Bool?) async throws {
        try begin(.webhooksEdit)
        defer { end() }
        guard supportsSubscriptions, item.socket == gateway.connectID, try await agentID() == item.agent else {
            throw WorkspaceClientError.ownerChanged
        }
        var fields: Object = ["action": .string(enabled == nil ? "remove" : "enabled"), "id": .string(item.id),
                              "revision": .string(item.revision), "agentId": .string(item.agent)]
        fields["enabled"] = enabled.map(JSON.boolean)
        let result = try await request("bighelp.subscriptions", fields, mutation: true)
        guard result["agentId"] == .string(item.agent), result["id"] == .string(item.id),
              let current = try? await subscriptions() else { throw WorkspaceClientError.outcomeUnknown }
        if let enabled {
            guard current.contains(where: { $0.id == item.id && $0.enabled == enabled && .string($0.revision) == result["revision"] })
            else { throw WorkspaceClientError.outcomeUnknown }
        } else if current.contains(where: { $0.id == item.id }) { throw WorkspaceClientError.outcomeUnknown }
    }
}
