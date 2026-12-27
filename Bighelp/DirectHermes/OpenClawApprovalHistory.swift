import Foundation

extension OpenClawAdministration {
    struct Decision: Identifiable, Equatable {
        let id: String
        let title: String
        let status: String
        let date: Date
        let detail: String
    }

    /// The native ledger is Gateway-wide and only contains the protocol's
    /// reviewer-safe presentations. Never join it to live secret evidence.
    func approvalHistory(cursor: String?) async throws -> (items: [Decision], next: String?) {
        var query: Object = ["limit": .integer(100)]
        query["cursor"] = cursor.map(JSON.string)
        let page = try await request("approval.history", query)
        let rows = try OpenClawWorkspace.rows(page["items"])
        let next = page["nextCursor"]?.string
        guard rows.count <= 100, next == nil || (next != cursor && next?.isEmpty == false) else {
            throw WorkspaceClientError.invalidResponse
        }
        let items = try rows.map { row -> Decision in
            guard let id = row["id"]?.string, !id.isEmpty, let when = row["resolvedAtMs"]?.number,
                  let status = row["status"]?.string, ["allowed", "denied", "expired", "cancelled"].contains(status),
                  let presentation = row["presentation"]?.object, let kind = presentation["kind"]?.string,
                  let title = (presentation["title"] ?? presentation["commandText"])?.string else {
                throw WorkspaceClientError.invalidResponse
            }
            let fields = row.filter { ["presentation", "turnActor", "source", "resolver", "reason", "createdAtMs",
                                      "expiresAtMs", "decision"].contains($0.key) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return Decision(id: kind + ":" + id, title: title, status: row["decision"]?.string ?? status,
                            date: Date(timeIntervalSince1970: when / 1000),
                            detail: String(decoding: try encoder.encode(fields), as: UTF8.self))
        }
        return (items, next)
    }
}
