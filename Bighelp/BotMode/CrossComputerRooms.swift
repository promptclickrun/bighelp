import Foundation

/// Device-side coordination for groups spanning computers without a common
/// hosted-room protocol. The ordinary hosted client still validates the wire
/// values, owns presentation and handles foreground/reconnect reconciliation.
@MainActor
final class CrossComputerRooms {
    typealias Room = CrossComputerRoom
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]
    typealias Native = @MainActor (WorkspaceOperation, Object) async throws -> Object
    typealias Execute = @MainActor (Room, Room.Attempt, CrossComputerRoomTurn, () throws -> Void) async throws -> String

    let home: UUID
    let authority: String
    private let directory: URL
    private let deviceOnly: Bool
    private let isOpenClaw: (UUID) -> Bool
    private let scope: (UUID) throws -> String
    private let current: () -> Bool
    private let execute: Execute
    private var active: [String: (turn: CrossComputerRoomTurn, job: Task<Void, Never>)] = [:]
    private var retired = false
    var isCurrent: Bool { !retired && current() }
    private var rooms: [String: Room]?
    private var unreadable = Set<String>()

    init(home: UUID, scopeID: String, directory: URL, deviceOnly: Bool, isOpenClaw: @escaping (UUID) -> Bool,
         scope: @escaping (UUID) throws -> String, current: @escaping () -> Bool, execute: @escaping Execute) {
        self.home = home
        authority = "device-" + scopeID
        self.directory = directory
        self.deviceOnly = deviceOnly
        self.isOpenClaw = isOpenClaw
        self.scope = scope
        self.current = current
        self.execute = execute
    }

    func retire() {
        retired = true
        for (_, item) in active {
            item.turn.end()
            item.job.cancel()
            if let interrupt = item.turn.interrupt { Task { try? await interrupt() } }
        }
        active.removeAll()
    }

    private func check() throws {
        guard !retired, current() else { throw WorkspaceClientError.ownerChanged }
    }

    func memberSeats(_ peers: [HermesBotModePeerCandidate], beside local: [HermesBotModeRoomMember]) throws
        -> [HermesBotModeRoomMember]? {
        try check()
        guard !peers.isEmpty else { return nil }
        let hosts = try peers.map { peer -> UUID in
            guard let id = UUID(uuidString: peer.hostID), id != home else { throw WorkspaceClientError.invalidRequest }
            return id
        }
        guard isOpenClaw(home) || hosts.contains(where: isOpenClaw) else { return nil }
        var ids = Set(local.map { $0.memberID.lowercased() })
        var handles = Set(local.map { $0.handle.lowercased() }).union(["everyone", "all", "user"])
        var seats = Set<String>()
        return try zip(peers, hosts).map { peer, host in
            let profile = peer.profileID
            guard seats.insert(host.uuidString + ":" + profile).inserted else { throw WorkspaceClientError.invalidRequest }
            let suffix = HermesBotModePeerMembers.slug(peer.hostName)
            let preferred = NativeBotModeHandles.preferred(profileID: profile, name: peer.name)
            var handle = String((preferred + "-" + suffix).prefix(108))
            var serial = 1
            while !handles.insert(handle.lowercased()).inserted {
                serial += 1
                handle = String((preferred + "-" + suffix).prefix(108)) + "-" + String(serial)
            }
            let id = "seat-" + UUID().uuidString
            guard ids.insert(id.lowercased()).inserted else { throw WorkspaceClientError.conflict }
            let marker = Room.peerPrefix + host.uuidString
            // Distinct from a RoomLink grant. The installation is the exact
            // saved host and the digest binds its authenticated principal.
            return HermesBotModeRoomMember(memberID: id, profile: profile, handle: handle, displayName: peer.name,
                target: ["kind": .string("peer"), "peer_id": .string(marker), "installation_id": .string(marker),
                         "profile": .string(profile), "capability_digest": .string(try scope(host))])
        }
    }

    static func peerHost(_ member: HermesBotModeRoomMember) -> UUID? {
        guard member.target["kind"] == .string("peer"), let marker = member.target["peer_id"]?.string,
              marker.hasPrefix(Room.peerPrefix), member.target["installation_id"] == .string(marker) else { return nil }
        return UUID(uuidString: String(marker.dropFirst(Room.peerPrefix.count)))
    }

    private func file(_ id: String) -> URL { directory.appendingPathComponent(id + ".json") }

    private func load() throws {
        try check()
        guard rooms == nil else { return }
        let fs = FileManager.default
        guard fs.fileExists(atPath: directory.path) else { rooms = [:]; return }
        var loaded: [String: Room] = [:]
        for url in try fs.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where url.pathExtension == "json" {
            let id = url.deletingPathExtension().lastPathComponent
            guard HermesBotModeWireCodec.identifier(id) else { continue }
            // A damaged or stale local journal cannot prevent the computer’s
            // other rooms from opening. Reserve its ID so its contents can
            // never be dispatched to the hosted transport by mistake.
            var room: Room
            do {
                room = try JSONDecoder().decode(Room.self, from: Data(contentsOf: url))
                guard room.authority == authority, room.home == home, room.id == id else {
                    throw WorkspaceClientError.ownerChanged
                }
                try HermesBotModeWireCodec.room(room.summary)
            } catch {
                unreadable.insert(id)
                continue
            }
            // No automatic resend after a crash. Only operations known to
            // have failed before admission can be retried.
            let interrupted = room.attempts.filter { [.preparing, .submitted].contains($0.phase) }
            for attempt in interrupted {
                try room.finish(attempt, output: nil, failure: attempt.phase == .preparing ? .retry : .discard)
            }
            if !interrupted.isEmpty { try write(room) }
            loaded[room.id] = room
        }
        rooms = loaded
    }

    private func write(_ room: Room) throws {
        try check()
        let data = try JSONEncoder().encode(room)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if canImport(Darwin)
        try data.write(to: file(room.id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: file(room.id), options: .atomic)
        #endif
        rooms?[room.id] = room
    }

    private var capabilities: HermesBotModeCapabilities {
        let methods = ["capabilities", "create", "list", "rename", "context", "state", "log", "send",
                       "stop", "retry", "discard", "approve", "disband"].map { "groups." + $0 }
        return .init(protocolVersion: 2, driver: true, persistentProcess: false, authorityGatewayID: authority,
                     roomLink: ["enabled": .boolean(false)], features: ["room_identity", "monotonic_log", "device_rooms"],
                     methods: methods, maxLogLimit: 16)
    }

    // Only a local record with an identical immutable roster authorizes
    // device execution. Hosted rooms still require the Gateway's authority.
    func capabilities(for state: HermesBotModeRoomState) -> HermesBotModeCapabilities? {
        guard isCurrent, state.authorityGatewayID == authority, let room = rooms?[state.roomID],
              room.disbanded == nil, room.members == state.members else { return nil }
        return capabilities
    }

    func perform(_ operation: WorkspaceOperation, _ input: Object, native: Native) async throws -> Object {
        try check()
        if operation == .groupsCapabilities {
            if deviceOnly, input["profile"] == nil, let value = try Room.encode(capabilities).object { return value }
            return try await native(operation, input)
        }
        guard operation != .groupsPeerRegister, operation != .groupsPeerInvite else {
            return try await native(operation, input)
        }
        try load()
        if operation == .groupsList { return try await list(input, native: native) }
        let id = try Room.identifier(input["room_id"])
        guard !unreadable.contains(id) else { throw WorkspaceClientError.conflict }
        if operation == .groupsCreate, let encoded = input["members"] {
            let seats = try JSONDecoder().decode([HermesBotModeRoomMember].self, from: JSONEncoder().encode(encoded))
            if deviceOnly || seats.contains(where: { Self.peerHost($0) != nil }) {
                guard let name = input["name"]?.string, HermesBotModeWireCodec.label(name),
                      (2...6).contains(seats.count), seats.allSatisfy(HermesBotModeWireCodec.member),
                      seats.contains(where: { $0.target["kind"] == .string("local") }),
                      Set(seats.map(\.memberID)).count == seats.count else { throw WorkspaceClientError.invalidRequest }
                for seat in seats where seat.target["kind"] == .string("peer") {
                    guard let host = Self.peerHost(seat), host != home,
                          seat.target["capability_digest"] == .string(try scope(host)) else {
                        throw WorkspaceClientError.ownerChanged
                    }
                }
                if let existing = rooms?[id] {
                    guard existing.members == seats, existing.disbanded == nil else { throw WorkspaceClientError.conflict }
                    return try state(existing)
                }
                let room = Room(id: id, home: home, authority: authority, members: seats, name: name)
                try write(room)
                return try state(room)
            }
        }
        guard var room = rooms?[id] else {
            guard !deviceOnly else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
            return try await native(operation, input)
        }
        guard room.disbanded == nil || operation == .groupsDisband ||
                (input["include_disbanded"] == .boolean(true) && [.groupsState, .groupsLog].contains(operation)) else {
            throw WorkspaceClientError.conflict
        }
        switch operation {
        case .groupsState: return try state(room)
        case .groupsLog: return try room.log(input)
        case .groupsRename, .groupsContext:
            let response = try room.edit(input, rename: operation == .groupsRename)
            try write(room)
            return response
        case .groupsSend:
            let (response, fresh) = try room.send(input)
            try write(room)
            for attempt in fresh { launch(room, attempt) }
            return response
        case .groupsStop, .groupsDisband: return try await stop(room, input, disband: operation == .groupsDisband)
        case .groupsRetry, .groupsDiscard: return try retry(room, input, discard: operation == .groupsDiscard)
        case .groupsApprove:
            guard let attempt = room.attempts.first(where: { $0.matches(input) }),
                  let turn = active[attempt.token]?.turn, let id = input["request_id"]?.string,
                  let choice = input["choice"]?.string else { throw WorkspaceClientError.conflict }
            try turn.decide(id: id, choice: choice)
            return ["approved": .boolean(true), "result": .object(["request_id": .string(id), "choice": .string(choice)])]
        default: throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
    }

    private func state(_ room: Room) throws -> Object {
        try room.state(approvals: active.compactMapValues { $0.turn.approval })
    }

    private func list(_ input: Object, native: Native) async throws -> Object {
        let offset = input["offset"]?.integer ?? 0, limit = input["limit"]?.integer ?? 50
        guard offset >= 0, (1...500).contains(limit) else { throw WorkspaceClientError.invalidRequest }
        let local = (rooms ?? [:]).values.filter { $0.disbanded == nil }.sorted { $0.id < $1.id }
        let rows = Array(local.dropFirst(offset).prefix(limit))
        var items = try rows.map { try Room.encode($0.summary) }
        var next: JSON = offset + items.count < local.count ? .integer(offset + items.count) : .null
        if !deviceOnly {
            if items.count == limit { next = .integer(offset + limit) }
            else {
                var params = input
                params["offset"] = .integer(max(0, offset - local.count))
                params["limit"] = .integer(limit - items.count)
                let page = try await native(.groupsList, params)
                try check()
                guard let hosted = page["rooms"]?.array else { throw WorkspaceClientError.invalidResponse }
                items += hosted
                if let cursor = page["next_offset"]?.integer {
                    guard cursor > 0, cursor < Int.max - local.count else { throw WorkspaceClientError.invalidResponse }
                    next = .integer(local.count + cursor)
                }
            }
        }
        return ["rooms": .array(items), "next_offset": next]
    }

    private func launch(_ room: Room, _ attempt: Room.Attempt) {
        let turn = CrossComputerRoomTurn { [weak self] in
            guard let self else { return false }
            return !retired && current() && active[attempt.token] != nil
        }
        let job = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { active[attempt.token] = nil }
            do {
                let text = try await execute(room, attempt, turn) {
                    try self.check()
                    try Task.checkCancellation()
                    guard self.active[attempt.token] != nil, var latest = self.rooms?[room.id],
                          let index = latest.attempts.firstIndex(where: { $0.token == attempt.token }) else {
                        throw WorkspaceClientError.ownerChanged
                    }
                    latest.attempts[index].phase = .submitted
                    try self.write(latest)
                }
                try check()
                guard var latest = rooms?[room.id], active[attempt.token] != nil else { return }
                try latest.finish(attempt, output: text)
                try write(latest)
            } catch {
                guard !retired, current(), active[attempt.token] != nil, var latest = rooms?[room.id],
                      let saved = latest.attempts.first(where: { $0.token == attempt.token }) else { return }
                let safe = saved.phase == .preparing || turn.confirmedFailure
                do {
                    try latest.finish(attempt, output: nil, failure: safe ? .retry : .discard)
                    try write(latest)
                } catch { /* The durable attempt will be reconciled when the room reopens. */ }
            }
        }
        active[attempt.token] = (turn, job)
    }

    private func retry(_ record: Room, _ input: Object, discard: Bool) throws -> Object {
        var room = record
        let key = (discard ? "discard:" : "retry:") + (try Room.identifier(input["task_id"]))
            + "-" + String(input["execution_generation"]?.integer ?? 0)
        if let previous = room.receipts[key] {
            guard previous["member"] == input["member_id"], let result = previous["result"]?.object else {
                throw WorkspaceClientError.conflict
            }
            return result
        }
        guard let index = room.attempts.firstIndex(where: { $0.matches(input) }),
              room.attempts[index].phase == (discard ? .discard : .retry) else { throw WorkspaceClientError.conflict }
        var attempt = room.attempts[index]
        if discard { try room.finish(attempt, output: nil) }
        else {
            attempt.generation += 1
            attempt.phase = .preparing
            room.attempts[index] = attempt
            try room.append("turn.started", attempt.coordinates)
        }
        let result: Object = [discard ? "discarded" : "retried": .boolean(true),
                              "task": .object(attempt.receipt(room.id, status: discard ? "cancelled" : "queued"))]
        room.receipts[key] = ["member": .string(attempt.memberID), "result": .object(result)]
        try write(room)
        if !discard { launch(room, attempt) }
        return result
    }

    private func stop(_ record: Room, _ input: Object, disband: Bool) async throws -> Object {
        let id = record.id
        let nonce = try Room.identifier(input["cancel_id"] ?? .string("disband"))
        let key = disband ? "disband" : "stop:" + nonce
        if let receipt = record.receipts[key] { return receipt }
        let targets = Set(record.attempts.map(\.token))
        for attempt in record.attempts where attempt.phase == .preparing {
            active[attempt.token]?.job.cancel()
        }
        for token in targets {
            if let interrupt = active[token]?.turn.interrupt { try await interrupt() }
        }
        try check()
        guard var room = rooms?[id], room.attempts.allSatisfy({ targets.contains($0.token) }) else {
            throw WorkspaceClientError.conflict
        }
        try room.append("room.stop_requested", ["cancel_id": .string(nonce)])
        for attempt in room.attempts {
            let running = active.removeValue(forKey: attempt.token)
            running?.turn.end()
            running?.job.cancel()
            try room.finish(attempt, output: nil)
        }
        var result: Object = ["cancelled": .integer(targets.count)]
        if disband {
            room.disbanded = Date.now.timeIntervalSince1970
            try room.append("room.disbanded", [:], actor: "system")
            result = ["tombstone": .object(["room_id": .string(id), "disbanded_at": .number(room.disbanded!)])]
        }
        room.receipts[key] = result
        try write(room)
        return result
    }
}
