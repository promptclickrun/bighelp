import Foundation

extension OpenClawAdministration {
    struct MemoryHit: Identifiable {
        let id = UUID()
        let title: String
        let excerpt: String
        fileprivate let agent: String
        fileprivate let socket: String
        fileprivate let reference: Object?
        fileprivate let start: Int
        var canRead: Bool { reference != nil }
    }

    struct MemorySearch {
        let results: [MemoryHit]
        let partial: Bool
    }

    var supportsMemorySearch: Bool {
        gateway.methods.isSuperset(of: ["memory.status", "memory.search"]) &&
            !gateway.scopes.isDisjoint(with: ["operator.read", "operator.write", "operator.admin"])
    }

    private func memoryProvider(_ agent: String) async throws -> String {
        let status = try await request("memory.status", ["agentId": .string(agent)])
        guard status["agentId"] == .string(agent), let provider = status["providerId"]?.string,
              Self.validName(provider, max: 128) else { throw WorkspaceClientError.invalidResponse }
        return provider
    }

    func searchMemory(_ query: String) async throws -> MemorySearch {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 2_048 else { throw WorkspaceClientError.invalidRequest }
        guard supportsMemorySearch else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        let agent = try await agentID()
        let provider = try await memoryProvider(agent)
        let response = try await request("memory.search", [
            "agentId": .string(agent), "query": .string(text), "maxResults": .integer(20), "version": .integer(2),
            "sources": .array([.string("memory")])
        ])
        guard response["agentId"] == .string(agent),
              response["providerId"] == nil || response["providerId"] == .string(provider),
              response["disabled"] != .boolean(true) else { throw WorkspaceClientError.invalidResponse }
        let rows = try OpenClawWorkspace.rows(response["hits"] ?? response["results"])
        guard rows.count <= 20 else { throw WorkspaceClientError.capacityExceeded }
        let hits: [MemoryHit] = rows.compactMap { row in
            guard row["source"] == nil || row["source"] == .string("memory"),
                  let excerpt = row["excerpt"]?.string ?? row["snippet"]?.string,
                  !excerpt.isEmpty, excerpt.utf8.count <= 32_768 else { return nil }
            let path = row["path"]?.string ?? ""
            var reference: Object?
            var start = row["startLine"]?.integer ?? 1
            if let ref = row["reference"]?.object {
                guard ref["providerId"] == .string(provider), let id = ref["id"]?.string, !id.isEmpty,
                      Set(ref.keys).isSubset(of: ["providerId", "id", "revision", "fragment"]),
                      ref.values.allSatisfy({ ($0.string?.utf8.count ?? Int.max) <= 2_048 }) else { return nil }
                reference = ref
                if provider == "memory-core", let fragment = ref["fragment"]?.string,
                   fragment.range(of: #"^L[0-9]+(-L[0-9]+)?$"#, options: .regularExpression) != nil {
                    // memory.get uses a line range and returns the document's
                    // reference without the search-only line fragment.
                    start = Int(fragment.dropFirst().prefix(while: \.isNumber)) ?? 1
                    reference?["fragment"] = nil
                }
            } else if provider == "memory-core", row["source"] == .string("memory"), Self.memoryPath(path) {
                // Stock memory-core returns legacy snippets without a reference.
                // Only construct identifiers for this bot's own Markdown files.
                reference = ["providerId": .string(provider), "id": .string(path)]
            }
            guard (1...10_000_000).contains(start) else { return nil }
            return MemoryHit(title: Self.memoryPath(path) ? path : "Memory", excerpt: excerpt,
                agent: agent, socket: gateway.connectID,
                reference: gateway.methods.contains("memory.get") ? reference : nil, start: max(1, start - 8))
        }
        return MemorySearch(results: hits, partial: response["warning"] != nil || response["stale"] == .boolean(true)
            || response["coverage"] == .string("partial") || hits.count != rows.count)
    }

    private static func memoryPath(_ path: String) -> Bool {
        guard path.utf8.count <= 1_024 else { return false }
        if path == "MEMORY.md" { return true }
        return path.hasPrefix("memory/") && path.hasSuffix(".md") &&
            path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                validName(String($0), max: 255)
            }
    }

    func previewMemory(_ hit: MemoryHit) async throws -> String {
        guard supportsMemorySearch, let ref = hit.reference, hit.socket == gateway.connectID,
              try await agentID() == hit.agent, try await memoryProvider(hit.agent) == ref["providerId"]?.string
        else { throw WorkspaceClientError.ownerChanged }
        let response = try await request("memory.get", [
            "agentId": .string(hit.agent), "reference": .object(ref),
            "from": .integer(hit.start), "lines": .integer(100)
        ])
        guard response["agentId"] == .string(hit.agent), response["reference"] == .object(ref),
              response["providerId"] == ref["providerId"], response["status"] == .string("ok"),
              let text = response["text"]?.string, text.utf8.count <= 256 * 1_024 else {
            throw WorkspaceClientError.invalidResponse
        }
        return text
    }
}
