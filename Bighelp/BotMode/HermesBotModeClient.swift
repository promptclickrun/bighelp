import Foundation

/// The identity that owns a Bot Mode transport. Results received after any of
/// these coordinates changes must not be applied to the newly selected host.
struct BighelpLinkHermesBotModeOwner: Equatable, Sendable {
    let accountID: String
    let hostID: String
    let connectionID: String
}

enum BighelpLinkHermesBotModeClientError: Error, Equatable {
    case ownerChanged
}

/// The typed transport for Hermes hosted-room (Bot Mode) operations. The
/// WorkspaceOperationPerforming initializer uses direct Hermes JSON-RPC; the
/// BighelpLinkWorkspaceClient initializer is retained for verified Link.
///
/// This type intentionally stays a thin protocol client. Hermes owns room
/// state, idempotency, fencing, and task lifecycle; bighelp only encodes the
/// official `groups.*` payloads and validates the typed responses.
@MainActor
final class BighelpLinkHermesBotModeClient: HermesBotModeCatalogClient, HermesBotModePeerRegistering {
    private let workspace: HermesBotModeOperationTransport
    private(set) var computerRooms: CrossComputerRooms?
    private let validateOwner: @MainActor () throws -> Void

    init(workspace: any WorkspaceOperationPerforming, owner: WorkspaceOwner, computerRooms: CrossComputerRooms? = nil) {
        self.computerRooms = computerRooms
        self.workspace = HermesBotModeOperationTransport { operation, payload in
            if let computerRooms {
                return try await computerRooms.perform(operation, payload) { operation, payload in
                    try await workspace.perform(operation, payload: payload, owner: owner)
                }
            }
            return try await workspace.perform(operation, payload: payload, owner: owner)
        }
        validateOwner = {
            guard workspace.owner == owner else { throw WorkspaceClientError.ownerChanged }
        }
    }

    init(
        workspace: BighelpLinkWorkspaceClient,
        owner: BighelpLinkHermesBotModeOwner,
        currentOwner: @escaping @MainActor () -> BighelpLinkHermesBotModeOwner?
    ) {
        self.workspace = HermesBotModeOperationTransport { operation, payload in
            guard let linkOperation = BighelpLinkWorkspaceOperation(rawValue: operation.rawValue) else {
                throw BighelpLinkWorkspaceClientError.invalidRequest
            }
            return try await workspace.perform(linkOperation, payload: payload)
        }
        validateOwner = {
            guard currentOwner() == owner else {
                throw BighelpLinkHermesBotModeClientError.ownerChanged
            }
        }
    }

    func groupsCapabilities() async throws -> HermesBotModeCapabilities {
        try await owned {
            let payload = try await workspace.perform(.groupsCapabilities, payload: [:])
            // Read-only: hosts add keys (the session path's `seatable_profiles`);
            // every key the app reads is still required and checked.
            let result = try decode(HermesBotModeCapabilities.self, from: payload)
            try HermesBotModeWireCodec.capabilities(result)
            return result
        }
    }

    /// One agent's RoomLink offer on this computer, for a room homed on another.
    func groupsRoomLink(profile: String) async throws -> HermesBotModeRoomLink {
        try requireNonEmpty(profile)
        return try await owned {
            let payload = try await workspace.perform(.groupsCapabilities, payload: ["profile": .string(profile)])
            let result = try decode(HermesBotModeCapabilities.self, from: payload)
            try HermesBotModeWireCodec.capabilities(result)
            guard result.protocolVersion == 2, result.supports("groups.peer.invite") else {
                throw HermesBotModeRoomLink.Problem.unavailable("unsupported")
            }
            return try HermesBotModeRoomLink.parse(roomLink: result.roomLink, profile: profile)
        }
    }

    /// Asks this computer for a grant letting one of its agents join a room
    /// homed on another computer.
    func groupsPeerInvite(
        profile: String, roomID: String, homeInstallID: String,
        authorityGatewayID: String, authorityEpoch: Int, memberID: String
    ) async throws -> HermesBotModePeerInvite {
        for value in [profile, roomID, homeInstallID, authorityGatewayID, memberID] { try requireNonEmpty(value) }
        guard authorityEpoch > 0 else { throw BighelpLinkWorkspaceClientError.invalidRequest }
        return try await owned {
            let payload = try await workspace.perform(.groupsPeerInvite, payload: [
                "profile": .string(profile), "room_id": .string(roomID),
                "home_install_id": .string(homeInstallID), "authority_gateway_id": .string(authorityGatewayID),
                "authority_epoch": .integer(authorityEpoch), "member_id": .string(memberID),
            ])
            guard Set(payload.keys) == ["grant", "target_profile", "catalog", "endpoint"],
                  let grant = payload["grant"]?.string, !grant.isEmpty, grant.utf8.count <= 8_192,
                  !grant.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  payload["target_profile"]?.string == profile,
                  let catalog = payload["catalog"]?.object else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            return HermesBotModePeerInvite(grant: grant,
                                           link: try HermesBotModeRoomLink.parse(catalog: catalog, profile: profile))
        }
    }

    /// Registers a grant on this computer, the room's home. Hermes probes the
    /// other computer before it answers, so success means the two can talk.
    func groupsPeerRegister(roomID: String, memberID: String, invite: HermesBotModePeerInvite) async throws {
        try requireNonEmpty(roomID)
        try requireNonEmpty(memberID)
        _ = try await owned {
            let payload = try await workspace.perform(.groupsPeerRegister, payload: [
                "room_id": .string(roomID), "member_id": .string(memberID),
                "target_url": .string(invite.link.endpointURL), "catalog": .object(invite.link.catalog),
                "target_profile": .string(invite.link.profile), "grant": .string(invite.grant),
            ])
            guard payload["registered"]?.boolean == true,
                  payload["target_install_id"]?.string == invite.link.installationID,
                  payload["target_profile"]?.string == invite.link.profile else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            return payload
        }
    }

    func groupsList(offset: Int, limit: Int) async throws -> HermesBotModeRoomListPage {
        guard offset >= 0, (1...500).contains(limit) else {
            throw BighelpLinkWorkspaceClientError.invalidRequest
        }
        return try await owned {
            let payload = try await workspace.perform(.groupsList, payload: [
                "offset": .integer(offset),
                "limit": .integer(limit),
                "include_disbanded": .boolean(false),
            ])
            let page = try decode(HermesBotModeRoomListPage.self, from: payload, exactKeys: [
                "rooms", "next_offset",
            ])
            try page.rooms.forEach(HermesBotModeWireCodec.room)
            // The session path pages the rooms this connection may see, so its
            // cursor can skip rooms past `offset + limit`; it only moves forward.
            let next = offset.addingReportingOverflow(page.rooms.count)
            guard !next.overflow, page.rooms.count <= limit,
                  page.nextOffset.map({ $0 >= next.partialValue && $0 > offset }) ?? true,
                  page.nextOffset == nil || page.rooms.count == limit,
                  Set(page.rooms.map(\.roomID)).count == page.rooms.count else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            return page
        }
    }

    func groupsRename(roomID: String, eventID: String, name: String) async throws -> HermesBotModeRoomState {
        try requireNonEmpty(roomID)
        try requireNonEmpty(eventID)
        guard HermesBotModeWireCodec.label(name) else { throw BighelpLinkWorkspaceClientError.invalidRequest }
        return try await owned {
            let payload = try await workspace.perform(.groupsRename, payload: [
                "room_id": .string(roomID),
                "event_id": .string(eventID),
                "name": .string(name),
            ])
            let room = try decodeRoom(from: payload)
            guard room.roomID == roomID,
                  let eventValue = payload["room"]?.object?["event"] else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            let event: HermesBotModeEvent
            do { event = try JSONDecoder().decode(HermesBotModeEvent.self, from: JSONEncoder().encode(eventValue)) }
            catch { throw BighelpLinkWorkspaceClientError.invalidResponse }
            try HermesBotModeWireCodec.event(event)
            guard event.roomID == roomID, event.eventID == eventID,
                  event.kind == "room.renamed", event.payload["name"]?.string == name else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            return room
        }
    }

    func groupsCreate(
        roomID: String,
        name: String,
        members: [HermesBotModeRoomMember]
    ) async throws -> HermesBotModeRoomState {
        try requireNonEmpty(roomID)
        guard HermesBotModeWireCodec.label(name),
              (2...6).contains(members.count),
              Set(members.map(\.memberID)).count == members.count,
              members.allSatisfy(HermesBotModeWireCodec.member) else {
            throw BighelpLinkWorkspaceClientError.invalidRequest
        }
        let memberValues = try members.map { try encode($0) }
        return try await owned {
            let payload = try await workspace.perform(.groupsCreate, payload: [
                "room_id": .string(roomID),
                "name": .string(name),
                "members": .array(memberValues),
            ])
            let room = try decodeRoom(from: payload)
            guard room.roomID == roomID, room.name == name, room.members == members else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            return room
        }
    }

    func groupsState(roomID: String, includeDisbanded: Bool) async throws -> HermesBotModeRoomState {
        try requireNonEmpty(roomID)
        return try await owned {
            let payload = try await workspace.perform(.groupsState, payload: [
                "room_id": .string(roomID),
                "include_disbanded": .boolean(includeDisbanded),
            ])
            let room = try decodeRoom(from: payload)
            guard room.roomID == roomID else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            return room
        }
    }

    func groupsSend(
        roomID: String,
        eventID: String,
        payload: HermesBotModeUserPayload
    ) async throws -> HermesBotModeSendResult {
        try requireNonEmpty(roomID)
        try requireNonEmpty(eventID)
        guard HermesBotModeWireCodec.identifier(payload.threadID),
              !payload.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              payload.text.utf8.count <= 64 * 1024 else {
            throw BighelpLinkWorkspaceClientError.invalidRequest
        }
        let userPayload = try encode(payload)
        return try await owned {
            let response = try await workspace.perform(.groupsSend, payload: [
                "room_id": .string(roomID),
                // Hermes uses this client supplied value as the idempotency key.
                "event_id": .string(eventID),
                "payload": userPayload,
            ])
            let result = try decode(HermesBotModeSendResult.self, from: response, exactKeys: [
                "event", "client_event_id", "accepted", "driver_started",
            ])
            try HermesBotModeWireCodec.event(result.event)
            guard result.accepted,
                  result.driverStarted,
                  result.event.roomID == roomID,
                  result.clientEventID == eventID,
                  result.event.kind == "message.user",
                  result.event.actor["kind"]?.string == "user",
                  result.event.threadID == payload.threadID,
                  let acceptedText = result.event.text,
                  acceptedText.utf8.elementsEqual(HermesBotModeWireCodec.canonicalUserText(payload.text).utf8) else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            return result
        }
    }

    func groupsLog(
        roomID: String,
        sinceSequence: Int,
        limit: Int,
        includeDisbanded: Bool
    ) async throws -> HermesBotModeLogPage {
        try requireNonEmpty(roomID)
        guard sinceSequence >= 0, (1...500).contains(limit) else {
            throw BighelpLinkWorkspaceClientError.invalidRequest
        }
        return try await owned {
            let payload = try await workspace.perform(.groupsLog, payload: [
                "room_id": .string(roomID),
                "since_seq": .integer(sinceSequence),
                "limit": .integer(limit),
                "include_disbanded": .boolean(includeDisbanded),
            ])
            // A read-only page ignores fields it doesn't use; every field it
            // does use is still required and checked below.
            let page = try decode(HermesBotModeLogPage.self, from: payload)
            guard page.events.count <= limit else { throw BighelpLinkWorkspaceClientError.invalidResponse }
            try page.events.forEach(HermesBotModeWireCodec.event)
            guard !page.authority.gatewayID.isEmpty,
                  page.authority.epoch > 0,
                  page.cursor >= sinceSequence,
                  page.latestSequence >= page.cursor,
                  page.hasMore == (page.cursor < page.latestSequence),
                  page.events.allSatisfy({ event in
                      event.roomID == roomID
                          && event.authorityEpoch.map { $0 > 0 && $0 <= page.authority.epoch } ?? true
                  }) else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            var previousSequence = sinceSequence
            for event in page.events {
                let nextSequence = previousSequence.addingReportingOverflow(1)
                guard !nextSequence.overflow,
                      event.sequence == nextSequence.partialValue else {
                    throw BighelpLinkWorkspaceClientError.invalidResponse
                }
                previousSequence = event.sequence
            }
            let lastReturnedSequence = page.events.last?.sequence ?? sinceSequence
            guard page.cursor == lastReturnedSequence,
                  !page.hasMore || !page.events.isEmpty else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            return page
        }
    }

    func groupsDisband(roomID: String) async throws {
        try requireNonEmpty(roomID)
        _ = try await owned {
            let payload = try await workspace.perform(.groupsDisband, payload: ["room_id": .string(roomID)])
            guard let tombstone = payload["tombstone"]?.object,
                  tombstone["room_id"]?.string == roomID,
                  let retiredAt = tombstone["disbanded_at"]?.number,
                  retiredAt.isFinite, retiredAt > 0 else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            // Hermes retains the tombstone after its bounded room history expires.
            if tombstone["history_expired"]?.boolean == true { return payload }
            let state = try await groupsState(roomID: roomID, includeDisbanded: true)
            guard state.disbandedAt != nil else { throw BighelpLinkWorkspaceClientError.invalidResponse }
            return payload
        }
    }

    func groupsStop(roomID: String, cancelID: String) async throws {
        try requireNonEmpty(roomID)
        try requireNonEmpty(cancelID)
        // Any answer means Hermes stopped the room; the app doesn't use the
        // count, so a field it doesn't know never turns a stop into a failure.
        _ = try await owned {
            try await workspace.perform(.groupsStop, payload: [
                "room_id": .string(roomID),
                "cancel_id": .string(cancelID),
            ])
        }
    }

    /// `attempt` is what the host's own retry action named. Each Hermes path
    /// refuses the other's shape, so only a host that listed it gets it back.
    func groupsRetry(
        roomID: String,
        taskID: String,
        attempt: HermesBotModeRetryAttempt?
    ) async throws -> HermesBotModeRetryResult {
        try requireNonEmpty(roomID)
        try requireNonEmpty(taskID)
        var request: [String: BighelpJSONValue] = ["room_id": .string(roomID), "task_id": .string(taskID)]
        if let attempt {
            try requireNonEmpty(attempt.memberID)
            guard attempt.executionGeneration > 0 else { throw BighelpLinkWorkspaceClientError.invalidRequest }
            request["member_id"] = .string(attempt.memberID)
            request["execution_generation"] = .integer(attempt.executionGeneration)
        }
        return try await owned {
            let payload = try await workspace.perform(.groupsRetry, payload: request)
            let result = try decode(HermesBotModeRetryResult.self, from: payload, exactKeys: [
                "retried", "task",
            ])
            guard result.retried,
                  result.task.roomID == roomID,
                  result.task.taskID == taskID,
                  !result.task.threadID.isEmpty,
                  !result.task.turnID.isEmpty,
                  ["queued", "settled", "failed", "cancelled"].contains(result.task.status),
                  result.task.executionGeneration > 0,
                  result.task.cancelGeneration >= 0 else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            return result
        }
    }

    /// Ends one turn Hermes lost track of, exactly as its discard action named it.
    func groupsDiscard(roomID: String, discard: HermesBotModePendingDiscard) async throws -> HermesBotModeTaskReceipt {
        try requireNonEmpty(roomID)
        try requireNonEmpty(discard.memberID)
        try requireNonEmpty(discard.taskID)
        guard discard.roomID == roomID, discard.executionGeneration > 0 else {
            throw BighelpLinkWorkspaceClientError.invalidRequest
        }
        return try await owned {
            let payload = try await workspace.perform(.groupsDiscard, payload: [
                "room_id": .string(roomID),
                "member_id": .string(discard.memberID),
                "task_id": .string(discard.taskID),
                "execution_generation": .integer(discard.executionGeneration),
            ])
            let result = try decode(HermesBotModeDiscardResult.self, from: payload, exactKeys: ["discarded", "task"])
            guard result.discarded,
                  result.task.roomID == roomID,
                  result.task.taskID == discard.taskID,
                  result.task.status == "cancelled",
                  result.task.executionGeneration == discard.executionGeneration else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            return result.task
        }
    }

    func groupsApprove(
        roomID: String,
        memberID: String,
        taskID: String,
        executionGeneration: Int,
        requestID: String,
        choice: HermesBotModeApprovalChoice
    ) async throws -> HermesBotModeApprovalReceipt {
        try requireNonEmpty(roomID)
        try requireNonEmpty(memberID)
        try requireNonEmpty(taskID)
        try requireNonEmpty(requestID)
        guard executionGeneration > 0 else {
            throw BighelpLinkWorkspaceClientError.invalidRequest
        }
        return try await owned {
            let payload = try await workspace.perform(.groupsApprove, payload: [
                "room_id": .string(roomID),
                "member_id": .string(memberID),
                "task_id": .string(taskID),
                "execution_generation": .integer(executionGeneration),
                "request_id": .string(requestID),
                "choice": .string(choice.rawValue),
            ])
            let receipt = try decode(HermesBotModeApprovalReceipt.self, from: payload, exactKeys: [
                "approved", "result",
            ])
            guard receipt.approved else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            return receipt
        }
    }

    /// Saves a room's settings. A retry with the same `event_id` gets the first save back.
    func groupsContext(roomID: String, intent: HermesBotModeContextIntent) async throws -> HermesBotModeRoomContext {
        try requireNonEmpty(roomID)
        try requireNonEmpty(intent.eventID)
        guard intent.context.isSavable else { throw BighelpLinkWorkspaceClientError.invalidRequest }
        return try await owned {
            let payload = try await workspace.perform(.groupsContext, payload: intent.request(roomID: roomID))
            guard let context = HermesBotModeRoomContext(json: payload["context"]),
                  let eventValue = payload["event"] else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            let event: HermesBotModeEvent
            do { event = try JSONDecoder().decode(HermesBotModeEvent.self, from: JSONEncoder().encode(eventValue)) }
            catch { throw BighelpLinkWorkspaceClientError.invalidResponse }
            try HermesBotModeWireCodec.event(event)
            guard event.roomID == roomID, event.eventID == intent.eventID, event.kind == "room.context_set" else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            return context
        }
    }

    func groupsContinue(roomID: String, discussionEventID: String) async throws -> HermesBotModeEvent {
        try requireNonEmpty(roomID)
        try requireNonEmpty(discussionEventID)
        return try await owned {
            let payload = try await workspace.perform(.groupsContinue, payload: [
                "room_id": .string(roomID),
                "discussion_event_id": .string(discussionEventID),
            ])
            guard payload["continued"]?.boolean == true, let eventValue = payload["event"] else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            let event: HermesBotModeEvent
            do { event = try JSONDecoder().decode(HermesBotModeEvent.self, from: JSONEncoder().encode(eventValue)) }
            catch { throw BighelpLinkWorkspaceClientError.invalidResponse }
            try HermesBotModeWireCodec.event(event)
            guard event.roomID == roomID, event.kind == "room.continued",
                  event.discussionEventID == discussionEventID else {
                throw BighelpLinkWorkspaceClientError.invalidResponse
            }
            return event
        }
    }

    private func owned<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        try requireCurrentOwner()
        let result = try await operation()
        try Task.checkCancellation()
        try requireCurrentOwner()
        return result
    }

    private func requireCurrentOwner() throws {
        try validateOwner()
    }

    private func requireNonEmpty(_ value: String) throws {
        guard HermesBotModeWireCodec.identifier(value) else {
            throw BighelpLinkWorkspaceClientError.invalidRequest
        }
    }

    private func encode<T: Encodable>(_ value: T) throws -> BighelpJSONValue {
        do {
            return try JSONDecoder().decode(
                BighelpJSONValue.self,
                from: JSONEncoder().encode(value)
            )
        } catch {
            throw BighelpLinkWorkspaceClientError.invalidRequest
        }
    }

    private func decode<T: Decodable>(
        _ type: T.Type,
        from payload: [String: BighelpJSONValue],
        exactKeys: Set<String>? = nil
    ) throws -> T {
        if let exactKeys, Set(payload.keys) != exactKeys {
            throw BighelpLinkWorkspaceClientError.invalidResponse
        }
        do {
            return try JSONDecoder().decode(
                type,
                from: JSONEncoder().encode(BighelpJSONValue.object(payload))
            )
        } catch {
            throw BighelpLinkWorkspaceClientError.invalidResponse
        }
    }

    /// The room in a `groups.*` answer, with `driver_status` when Hermes sends it. Hermes adds
    /// fields to these answers (`groups.state` gained `context`); the ones the app doesn't use
    /// are ignored, and the room itself is still checked in full.
    private func decodeRoom(from payload: [String: BighelpJSONValue]) throws -> HermesBotModeRoomState {
        guard let roomValue = payload["room"] else {
            throw BighelpLinkWorkspaceClientError.invalidResponse
        }
        do {
            let room = try JSONDecoder().decode(
                HermesBotModeRoomState.self,
                from: JSONEncoder().encode(roomValue)
            )
            try HermesBotModeWireCodec.room(room)
            var driverStatus: [String: BighelpJSONValue]?
            if let rawDriverStatus = payload["driver_status"] {
                guard case .object(let status) = rawDriverStatus else {
                    throw BighelpLinkWorkspaceClientError.invalidResponse
                }
                driverStatus = status
            }
            // A context the app can't read hides the room's settings; the room still opens.
            return HermesBotModeRoomState(
                roomID: room.roomID,
                name: room.name,
                members: room.members,
                authorityGatewayID: room.authorityGatewayID,
                authorityEpoch: room.authorityEpoch,
                revision: room.revision,
                createdAt: room.createdAt,
                updatedAt: room.updatedAt,
                latestSequence: room.latestSequence,
                disbandedAt: room.disbandedAt,
                driverStatus: driverStatus,
                context: HermesBotModeRoomContext(json: payload["context"])
            )
        } catch {
            if let error = error as? BighelpLinkWorkspaceClientError {
                throw error
            }
            throw BighelpLinkWorkspaceClientError.invalidResponse
        }
    }

    @MainActor
    private struct HermesBotModeOperationTransport {
        let invoke: (WorkspaceOperation, [String: BighelpJSONValue]) async throws -> [String: BighelpJSONValue]

        func perform(
            _ operation: WorkspaceOperation,
            payload: [String: BighelpJSONValue]
        ) async throws -> [String: BighelpJSONValue] {
            try await invoke(operation, payload)
        }
    }
}
typealias HermesHostedRoomClient = BighelpLinkHermesBotModeClient
