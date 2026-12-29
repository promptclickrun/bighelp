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
        var result: [JSON] = []
        for row in rows {
            guard let emoji = row.object?["emoji"]?.string, !emoji.isEmpty else { return nil }
            result.append(.object(["emoji": .string(emoji), "author": .string("user")]))
        }
        return result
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
            if let value = all[target.entry], Self.reactions(value) == nil { throw DirectHermesError.invalidResponse }
            rows = all[target.entry]?.array ?? []
        }
        // One reaction per person on a message: the others this pairing set go. Taking back one
        // that someone else set changes nothing there, and it stays in the answer.
        for other in rows.compactMap({ $0.object?["emoji"]?.string }) where other != params["emoji"]?.string {
            rows = try await set(other, remove: true)
        }
        guard let list = Self.reactions(.array(rows)) else { throw DirectHermesError.invalidResponse }
        return .object(["row_id": .integer(target.row), "reactions": .array(list)])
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
              !entry.isEmpty, let list = Self.reactions(payload["reactions"]) else { return [] }
        session.reactionRevision &+= 1
        guard let number = session.entryRows[entry], let row = session.entries[number] else { return [] }
        return [session.event("message.reaction", ["row_id": .integer(number), "role": .string(row.role),
                                                    "reactions": .array(list)])]
    }
}

/// A nil return chooses Hermes' HTTP history. An unavailable OpenClaw snapshot must
/// fail instead, so no caller tries to reconstruct it by paging through the chat.
@MainActor
protocol OpenClawReactionReading: AnyObject {
    func openClawReactions(sessionID: String, profile: String, previous: [Int: String]) async throws
        -> DirectHermesDurableReactionSnapshot?
}

extension DirectHermesClient: OpenClawReactionReading {
    func openClawReactions(sessionID: String, profile: String, previous: [Int: String]) async throws
        -> DirectHermesDurableReactionSnapshot? {
        guard savedConnection.isOpenClaw else { return nil }
        guard let gateway = openClaw else { throw DirectHermesError.notConnected }
        let result = try await gateway.reactionSnapshot(sessionID: sessionID, profile: profile, previous: previous)
        guard openClaw === gateway else { throw DirectHermesError.notConnected }
        return result
    }
}

extension OpenClawGateway {
    /// One map for the whole physical chat. Most turns need no transcript at all.
    /// A reaction on a just-saved entry can beat the next history read. Fetch at most
    /// one recent window for addresses only, never guess a row from text or position.
    func reactionSnapshot(sessionID: String, profile: String, previous: [Int: String]) async throws
        -> DirectHermesDurableReactionSnapshot {
        guard methods.contains("session.reactions.list"), let session = sessions[sessionID],
              session.profile == profile else { throw DirectHermesError.notConnected }
        let revision = session.reactionRevision
        func checkSession() throws {
            try Task.checkCancellation()
            guard session.attached, session.reactionRevision == revision,
                  sessions[sessionID] === session, keyIndex[session.key] == sessionID else {
                throw DirectHermesError.notConnected
            }
        }
        try checkSession()
        let saved = try await call("session.reactions.list", ["sessionKey": .string(session.key)]).object
        try checkSession()
        guard let saved, saved["sessionId"] == .string(sessionID),
              saved["sessionKey"] == nil || saved["sessionKey"] == .string(session.key),
              saved["hasMore"] == nil || saved["hasMore"] == .boolean(false),
              saved["truncated"] == nil || saved["truncated"] == .boolean(false),
              let all = saved["reactions"]?.object, all.count <= 4_096 else {
            throw DirectHermesError.invalidResponse
        }
        var lists: [String: [JSON]] = [:]
        for (entry, value) in all {
            guard !entry.isEmpty, let rows = Self.reactions(value) else { throw DirectHermesError.invalidResponse }
            if !rows.isEmpty { lists[entry] = rows }
        }
        if lists.keys.contains(where: { session.entryRows[$0] == nil }) {
            let page = try await call("chat.history", ["sessionKey": .string(session.key), "limit": .integer(200)]).object
            try checkSession()
            guard page?["sessionId"] == .string(sessionID), page?["sessionKey"] == .string(session.key),
                  page?["windowReset"] != .boolean(true), let rows = page?["messages"]?.array, rows.count <= 200 else {
                throw DirectHermesError.invalidResponse
            }
            var found: [Int: (id: String, role: String)] = [:]
            var seen = Set<String>()
            for row in rows {
                guard let message = row.object, let role = message["role"]?.string,
                      let meta = message["__openclaw"]?.object, let number = meta["seq"]?.integer, number > 0,
                      let entry = meta["id"]?.string, !entry.isEmpty, seen.insert(entry).inserted,
                      found[number] == nil, session.entries[number].map({ $0.id == entry && $0.role == role }) ?? true,
                      session.entryRows[entry].map({ $0 == number }) ?? true else {
                    throw DirectHermesError.invalidResponse
                }
                found[number] = (entry, role)
            }
            for (number, entry) in found { session.recordEntry(number, entry.id, entry.role) }
        }

        // Explicit empty lists override reactions baked into previously loaded messages.
        // Unmapped entries outside the latest window must never clear an unaddressed row.
        var values: [Int: DirectHermesMessageReaction] = [:]
        var roles = previous
        for entry in lists.keys {
            guard let number = session.entryRows[entry], let row = session.entries[number],
                  row.id == entry, ["user", "assistant"].contains(row.role) else { continue }
            roles[number] = row.role
        }
        guard roles.count <= 4_096 else { throw DirectHermesError.invalidResponse }
        for (number, role) in roles {
            let entry = session.entries[number]
            guard entry?.role == role || (entry == nil && lists.isEmpty) else { continue }
            let rows = entry.flatMap { lists[$0.id] } ?? []
            values[number] = try DirectHermesMessageReaction(event: .init(type: "message.reaction",
                sessionID: sessionID, payload: ["row_id": .integer(number), "role": .string(role),
                                              "reactions": .array(rows)], sequence: nil))
        }
        return .init(reactionsByRowID: values)
    }
}
