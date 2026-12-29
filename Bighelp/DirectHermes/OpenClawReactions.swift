import Foundation

/// Tapbacks on a message. Hermes names a message by its row number and keeps one reaction per person;
/// the Gateway names it by its transcript entry and keeps each emoji with who set it. Every paired
/// device has the same identity there, so a reaction set on one shows on the others, and the Gateway
/// tells the bot about it at its next turn, as Hermes does.
extension OpenClawGateway {
    /// The Gateway's rows for one message, as the list the app draws. Every operator's reaction reads
    /// as the person's: the app shows the person's and the bot's, and a bot sets none here.
    static func reactions(_ value: JSON?) -> [JSON]? {
        guard let rows = value?.array, rows.count <= 64 else { return nil }
        return rows.compactMap { row in
            guard let emoji = row.object?["emoji"]?.string, !emoji.isEmpty else { return nil }
            return .object(["emoji": .string(emoji), "author": .string("user")])
        }
    }

    /// Hermes' `message.react`: a row the app has read, or the newest message of a role it has not
    /// read again yet. A nil emoji takes the reaction back.
    func react(_ session: OpenClawSession, _ params: Object) async throws -> JSON {
        guard methods.contains("session.reactions.set"), params["author"] == .string("user") else {
            throw DirectHermesError.rpcRejected(code: -32601)
        }
        // The newest page says which entries the chat holds now, also after a message was taken back.
        let newest = try await history(session, latest: 1, includeEntryIDs: true).compactMap { value -> (row: Int, entry: String, role: String)? in
            guard let row = value.object, let number = row["id"]?.integer, let entry = row["entry_id"]?.string,
                  let role = row["role"]?.string else { return nil }
            return (number, entry, role)
        }
        let target: (row: Int, entry: String)?
        if let row = params["row_id"]?.integer {
            // An older row keeps the entry the app was last given for it.
            target = newest.first { $0.row == row }.map { ($0.row, $0.entry) } ?? session.entries[row].map { (row, $0.id) }
        } else {
            target = newest.last { $0.role == params["newest_role"]?.string }.map { ($0.row, $0.entry) }
        }
        guard let target else {
            throw DirectHermesError.rpcRejected(code: -32000, message: HermesRefusalMessage("unknown message", openClaw: true))
        }
        func set(_ emoji: String, remove: Bool = false) async throws -> [JSON] {
            var request: Object = ["sessionKey": .string(session.key), "messageId": .string(target.entry), "emoji": .string(emoji)]
            if remove { request["remove"] = .boolean(true) }
            let reply = try await call("session.reactions.set", request).object
            guard reply?["messageId"] == .string(target.entry), let rows = reply?["reactions"]?.array else {
                throw DirectHermesError.invalidResponse
            }
            return rows
        }
        var rows: [JSON]
        if let emoji = params["emoji"]?.string {
            rows = try await set(emoji)
        } else {
            let saved = try await call("session.reactions.list", ["sessionKey": .string(session.key)]).object
            guard saved?["sessionId"] == .string(session.id), let all = saved?["reactions"]?.object else {
                throw DirectHermesError.invalidResponse
            }
            rows = all[target.entry]?.array ?? []
        }
        // One reaction per person on a message: the others this pairing set go. Taking back one
        // that someone else set changes nothing there, and it stays in the answer.
        for other in rows.compactMap({ $0.object?["emoji"]?.string }) where other != params["emoji"]?.string {
            rows = try await set(other, remove: true)
        }
        return .object(["row_id": .integer(target.row), "reactions": .array(Self.reactions(.array(rows)) ?? [])])
    }

    /// A chat read again carries its saved reactions on the rows, as Hermes' history does.
    func withReactions(_ rows: [JSON], of session: OpenClawSession) async -> [JSON] {
        guard methods.contains("session.reactions.list"), !rows.isEmpty,
              let saved = try? await call("session.reactions.list", ["sessionKey": .string(session.key)]).object,
              saved["sessionId"] == .string(session.id), let all = saved["reactions"]?.object, !all.isEmpty else { return rows }
        return rows.map { value in
            guard var row = value.object, let number = row["id"]?.integer, let entry = session.entries[number],
                  let list = Self.reactions(all[entry.id]), !list.isEmpty else { return value }
            row["display_metadata"] = .object(["reactions": .array(list)])
            return .object(row)
        }
    }

    /// A reaction set on any device, for the row the open chat holds. A message the app has not
    /// read gets it at its next read.
    func reacted(_ payload: Object) -> [Wire] {
        guard let key = payload["sessionKey"]?.string, let id = keyIndex[key], let session = sessions[id],
              session.attached, payload["sessionId"] == .string(id), let entry = payload["messageId"]?.string,
              let row = session.entries.first(where: { $0.value.id == entry }),
              let list = Self.reactions(payload["reactions"]) else { return [] }
        return [session.event("message.reaction", ["row_id": .integer(row.key), "role": .string(row.value.role),
                                                    "reactions": .array(list)])]
    }
}
