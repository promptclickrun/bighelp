import Foundation

extension OpenClawAdministration {
    enum SectionKind: String {
        case gateway = "Gateway configuration"
        case servers = "MCP servers"
        case hooks = "Webhook configuration"

        var path: [String] {
            switch self {
            case .gateway: []
            case .servers: ["mcp", "servers"]
            case .hooks: ["hooks"]
            }
        }
    }

    struct Document {
        let section: SectionKind
        let settings: Settings
        let text: String
        let socket: String
    }

    struct Change {
        fileprivate let document: Document
        fileprivate let delta: Object
        fileprivate let replacements: [String]
        let paths: [String]
        let removesProtectedSettings: Bool
    }

    // Use the Gateway's redaction sentinel, and mask sensitive custom plugin
    // fields which older Gateways may not recognise. Only this projection can
    // reach the editor. Neither the resolved config nor raw JSON5 is exposed.
    private static let mask = "__OPENCLAW_REDACTED__"

    private static func project(_ value: JSON, key: String = "", depth: Int = 0) throws -> JSON {
        guard depth < 64 else { throw WorkspaceClientError.capacityExceeded }
        if value == .null { return value }
        let sensitive = #"(?i)(?:secret|password|passwd|credential|bearer|access.?key|private.?key|api.?key|token|authorization|cookie|^headers$|^env$|^args$)"#
        if key.range(of: sensitive, options: .regularExpression) != nil,
           value.boolean == nil && value.number == nil {
            return .string(mask)
        }
        switch value {
        case .object(let fields):
            var result: Object = [:]
            for (child, field) in fields {
                result[child] = try project(field, key: child, depth: depth + 1)
            }
            return .object(result)
        case .array(let items): return .array(try items.map { try project($0, depth: depth + 1) })
        case .string(let text):
            if text.contains(mask) || text.localizedCaseInsensitiveContains("bearer ") ||
                (text.contains("://") && (text.contains("@") || text.contains("?"))) ||
                HermesLogRedactor.redact(text) != text { return .string(mask) }
            return value
        default: return value
        }
    }

    func document(_ section: SectionKind) async throws -> Document {
        let state = try await settings()
        let response = try await request("config.get", [:])
        guard response["hash"] == .string(state.hash), let source = response["sourceConfig"]?.object else {
            throw WorkspaceClientError.conflict
        }
        var value = JSON.object(source)
        for key in section.path {
            guard let fields = value.object else { throw WorkspaceClientError.invalidResponse }
            value = fields[key] ?? .object([:])
        }
        guard value.object != nil else { throw WorkspaceClientError.invalidResponse }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let body = try encoder.encode(Self.project(value))
        guard body.count <= 1_048_576 else { throw WorkspaceClientError.capacityExceeded }
        return Document(section: section, settings: state, text: String(decoding: body, as: UTF8.self),
                        socket: gateway.connectID)
    }

    /// A live schema path is much smaller than config.schema. Never put
    /// examples, arbitrary defaults or remote validation diagnostics in the UI.
    func schemaHint(_ path: String) async throws -> String {
        guard !path.isEmpty, path.utf8.count <= 256,
              path.range(of: #"^[A-Za-z0-9_.*\[\]-]+$"#, options: .regularExpression) != nil else {
            throw WorkspaceClientError.invalidRequest
        }
        let result = try await request("config.schema.lookup", ["path": .string(path)])
        guard let schema = result["schema"]?.object else { throw WorkspaceClientError.invalidResponse }
        var lines = [schema["title"]?.string ?? path]
        if let description = schema["description"]?.string ?? result["hint"]?.object?["help"]?.string {
            lines.append(String(description.prefix(1_500)))
        }
        if let reload = result["reloadKind"]?.string { lines.append("Reload • " + reload) }
        for child in (result["children"]?.array ?? []).prefix(100) {
            guard let key = child.object?["key"]?.string else { continue }
            let type = child.object?["type"]?.string ?? "value"
            let required = child.object?["required"] == .boolean(true) ? " · required" : ""
            lines.append(key + " · " + type + required)
        }
        return HermesLogRedactor.redact(lines.joined(separator: "\n"))
    }

    func review(_ document: Document, text: String) throws -> Change {
        try check()
        guard document.socket == gateway.connectID, capabilities.contains(.configEdit) else {
            throw WorkspaceClientError.ownerChanged
        }
        guard text.utf8.count <= 1_048_576, let old = try? JSONDecoder().decode(Object.self, from: Data(document.text.utf8)),
              let proposed = try? JSONDecoder().decode(Object.self, from: Data(text.utf8)) else {
            throw WorkspaceClientError.invalidRequest
        }
        var paths: [String] = []
        var removesProtectedSettings = false
        var replacements: [String] = []
        func containsMask(_ value: JSON?) -> Bool {
            switch value {
            case .string(let text): text.contains(Self.mask)
            case .array(let rows): rows.contains(where: containsMask)
            case .object(let values): values.values.contains(where: containsMask)
            default: false
            }
        }
        func delta(_ old: Object, _ new: Object, path: [String]) throws -> Object {
            guard path.count < 64 else { throw WorkspaceClientError.capacityExceeded }
            var patch: Object = [:]
            for key in Set(old.keys).union(new.keys).sorted() where old[key] != new[key] {
                guard !key.isEmpty, key.utf8.count <= 256, !["__proto__", "constructor", "prototype", "$include"].contains(key),
                      key.rangeOfCharacter(from: .controlCharacters) == nil else { throw WorkspaceClientError.invalidRequest }
                let destination = path + [key]
                if let children = new[key]?.object, old[key] == nil || old[key]?.object != nil {
                    patch[key] = .object(try delta(old[key]?.object ?? [:], children, path: destination))
                    if children.isEmpty { paths.append(destination.joined(separator: ".")) }
                    continue
                }
                // Deleting a whole server or supplying a completely new command
                // argument list is a separate, destructive action in the MCP editor.
                // A masked credential can never be moved, substituted or submitted.
                guard !containsMask(new[key]), new[key] != .null else {
                    throw WorkspaceClientError.unavailable(.policyRestricted)
                }
                if containsMask(old[key]) {
                    let removingServer = path == SectionKind.servers.path && new[key] == nil
                    let replacingArgs = path.count == 3 && path.starts(with: SectionKind.servers.path)
                        && key == "args" && (new[key] == nil || new[key]?.array != nil)
                    guard document.section == .servers, removingServer || replacingArgs else {
                        throw WorkspaceClientError.unavailable(.policyRestricted)
                    }
                    removesProtectedSettings = true
                }
                let field = destination.joined(separator: ".")
                if new[key]?.array != nil || old[key]?.array != nil {
                    guard !destination.contains(where: { $0.contains(".") || $0.contains("[") || $0.contains("*") }) else {
                        throw WorkspaceClientError.invalidRequest
                    }
                    replacements.append(field)
                }
                paths.append(field)
                patch[key] = new[key] ?? .null
            }
            return patch
        }
        var changes = try delta(old, proposed, path: document.section.path)
        guard !changes.isEmpty, !paths.isEmpty, paths.count <= 1_024 else { throw WorkspaceClientError.invalidRequest }
        for key in document.section.path.reversed() { changes = [key: .object(changes)] }
        return Change(document: document, delta: changes, replacements: replacements, paths: paths,
                      removesProtectedSettings: removesProtectedSettings)
    }

    func save(_ change: Change) async throws {
        try begin(.configEdit)
        defer { end() }
        let doc = change.document
        guard try await document(doc.section).text == doc.text, doc.socket == gateway.connectID else {
            throw WorkspaceClientError.conflict
        }
        let result = try await patch(change.delta, settings: doc.settings, replacing: change.replacements)
        guard result.hash != doc.settings.hash else { throw WorkspaceClientError.outcomeUnknown }
    }
}
