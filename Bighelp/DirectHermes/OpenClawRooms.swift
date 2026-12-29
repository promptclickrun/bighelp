import Foundation

extension OpenClawGateway {
    /// OpenClaw's sessions.groups organizes sessions into folders. Only the
    /// optional coordinator implements a shared room with a durable turn log.
    var roomCapabilities: Set<WorkspaceCapability> {
        guard canSend, methods.contains("bighelp.groups") else { return [] }
        var features: Set<WorkspaceCapability> = [.groupsRead, .groupActivity]
        if scopes.contains("operator.approvals") || scopes.contains("operator.admin") {
            features.formUnion([.groupsCreate, .groupsSend, .groupsRename, .groupsStop, .groupsRetry,
                                .groupsApprove, .groupsDisband, .groupPersonContext])
        }
        return features
    }

    func roomRPC(_ method: String, _ params: Object) async throws -> JSON {
        guard roomCapabilities.contains(.groupsRead) else { throw DirectHermesError.rpcRejected(code: -32601) }
        switch method {
        case "groups.activity.open", "groups.activity.poll", "groups.activity.close":
            return try roomActivity.page(method, params)
        case "groups.capabilities", "groups.list", "groups.log", "groups.state": break
        case "groups.create", "groups.send", "groups.rename", "groups.context", "groups.stop",
             "groups.retry", "groups.discard", "groups.approve", "groups.disband":
            guard roomCapabilities.contains(.groupsSend) else { throw DirectHermesError.rpcRejected(code: 4030) }
        default: throw DirectHermesError.rpcRejected(code: -32601)
        }
        let result = try await call("bighelp.groups", ["method": .string(method), "input": .object(params)])
        guard var fields = result.object else { throw DirectHermesError.invalidResponse }
        // Only this connection sees transient routing identifiers. Never pass
        // raw member session keys or run IDs into the room persistence layer.
        if let bindings = fields.removeValue(forKey: "room_attempts") {
            guard let id = fields["room"]?.object?["room_id"]?.string, params["room_id"] == .string(id),
                  let rows = bindings.array, rows.count <= 24 else { throw DirectHermesError.invalidResponse }
            roomActivity.update(id, rows: rows)
        }
        if method == "groups.stop" || method == "groups.disband", let id = params["room_id"]?.string {
            roomActivity.update(id, rows: [])
        }
        return .object(fields)
    }
}

/// A bounded, socket-local projection of live member turns. Authoritative
/// state polls refresh the bindings. No feed data survives a reconnect.
@MainActor
final class OpenClawRoomActivity {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    private struct Binding {
        let key: String
        let room: String
        let coordinates: Object
        let expires: Int
    }
    private struct Feed {
        let room: String
        let opened: Int
        var cursor = 0
        var dropped = 0
        var rows: [JSON] = []
    }
    private var feeds: [String: Feed] = [:]
    private var runs: [String: Binding] = [:]
    private let runtime = UUID().uuidString
    private var now: Int { Int(Date.now.timeIntervalSince1970 * 1_000) }

    func update(_ room: String, rows: [JSON]) {
        let time = now
        runs = runs.filter { $0.value.room != room && $0.value.expires > time }
        for row in rows {
            guard let info = row.object, let key = info["sessionKey"]?.string,
                  key.range(of: "^agent:[a-z0-9_-]{1,64}:bighelp-room:[a-f0-9-]{36}$", options: .regularExpression) != nil,
                  let run = info["runId"]?.string, UUID(uuidString: run) != nil, runs.count < 256,
                  ["memberId", "threadId", "turnId", "taskId"].allSatisfy({
                      guard let id = info[$0]?.string else { return false }
                      return !id.isEmpty && id.utf8.count <= 128
                  }), (info["executionGeneration"]?.integer ?? 0) > 0 else { continue }
            var coordinates: Object = ["roomId": .string(room)]
            for field in ["memberId", "threadId", "turnId", "taskId", "executionGeneration", "sourceSequence"] {
                coordinates[field] = info[field] ?? .null
            }
            runs[run] = Binding(key: key, room: room, coordinates: coordinates, expires: time + 6_000)
        }
    }

    func observe(_ name: String, _ payload: Object) {
        guard let run = payload["runId"]?.string, let binding = runs[run], binding.expires > now,
              payload["sessionKey"] == .string(binding.key) else { return }
        if name == "chat", ["final", "error", "aborted"].contains(payload["state"]?.string ?? "") {
            runs[run] = nil
            return
        }
        guard name == "agent", payload["stream"] == .string("tool"), let tool = payload["data"]?.object,
              let phase = tool["phase"]?.string, ["start", "result"].contains(phase),
              let id = tool["toolCallId"]?.string, let title = tool["name"]?.string,
              !id.isEmpty, !title.isEmpty, id.utf8.count <= 512, title.utf8.count <= 128,
              !(id + title).unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return }
        var row = binding.coordinates
        row["kind"] = .string(phase == "start" ? "tool.started" : "tool.completed")
        row["tool"] = .object(["id": .string(id), "name": .string(OpenClawTool(title).name), "durationMs": .null])
        // Arguments and results may contain private data outside the shared chat.
        row["arguments"] = .object(["state": .string("omitted_sensitive"), "text": .null])
        row["result"] = row["arguments"]
        for stream in feeds.keys where feeds[stream]?.room == binding.room { append(row, stream: stream) }
    }

    private func append(_ row: Object, stream: String) {
        guard var feed = feeds[stream] else { return }
        var event = row
        feed.cursor += 1
        event["observationSequence"] = .integer(feed.cursor)
        event["observedAt"] = .integer(max(feed.opened, now))
        if feed.rows.count >= 128 {
            feed.rows.removeFirst()
            feed.dropped += 1
        }
        feed.rows.append(.object(event))
        feeds[stream] = feed
    }

    func page(_ method: String, _ params: Object) throws -> JSON {
        guard let room = params["roomId"]?.string, params["peer"] == nil else {
            throw WorkspaceClientError.invalidRequest
        }
        let time = now
        let id: String
        let after: Int
        let limit: Int
        if method == "groups.activity.open" {
            guard feeds.count < 64 else { throw WorkspaceClientError.capacityExceeded }
            id = UUID().uuidString
            feeds[id] = Feed(room: room, opened: time)
            after = 0
            limit = 8
        } else {
            guard let stream = params["streamId"]?.string, let feed = feeds[stream], feed.room == room else {
                throw WorkspaceClientError.ownerChanged
            }
            if method == "groups.activity.close" {
                feeds[stream] = nil
                return .object(["schemaVersion": .integer(1), "roomId": .string(room), "streamId": .string(stream),
                                "closed": .boolean(true)])
            }
            guard let cursor = params["after"]?.integer, (0...feed.cursor).contains(cursor),
                  let count = params["limit"]?.integer, (1...8).contains(count) else {
                throw WorkspaceClientError.invalidRequest
            }
            id = stream
            after = cursor
            limit = count
            if cursor == feed.cursor {
                for binding in runs.values where binding.room == room && binding.expires > time {
                    var row = binding.coordinates
                    row["kind"] = .string("member.responding")
                    append(row, stream: id)
                }
            }
        }
        guard let feed = feeds[id] else { throw WorkspaceClientError.ownerChanged }
        let reset = after < feed.dropped
        let rows = reset ? [] : Array(feed.rows.dropFirst(after - feed.dropped).prefix(limit))
        let cursor = reset ? feed.cursor : after + rows.count
        return .object([
            "schemaVersion": .integer(1), "roomId": .string(room), "runtimeId": .string(runtime),
            "streamId": .string(id), "openedAt": .integer(feed.opened), "expiresAt": .integer(time + 60_000),
            "sourceState": .string(feed.cursor > 0 ? "observed" : "registered_unobserved"),
            "upstreamLoss": .string("unobservable"), "cursor": .integer(cursor), "highWater": .integer(feed.cursor),
            "hasMore": .boolean(cursor < feed.cursor), "resetRequired": .boolean(reset),
            "resetReason": reset ? .string("buffer_loss") : .null,
            "droppedTotal": .integer(feed.dropped), "projectionDrops": .integer(0), "events": .array(rows),
        ])
    }
}
