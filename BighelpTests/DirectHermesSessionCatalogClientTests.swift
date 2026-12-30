import Foundation
import Testing
@testable import Bighelp

@MainActor
struct DirectHermesSessionCatalogClientTests {
    @Test(arguments: [false, true])
    func globalInventoryAssignsOnlyReplayProvenOwnerRegardlessOfProfileOrder(reversed: Bool) async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.activeSessions = [Self.activeSession(stored: "shared", status: "working")]
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.ownershipProfiles(reversed: reversed)
            case .sessionsList:
                let profile = try #require(payload["profile"]?.string)
                return Self.ownershipPage([Self.session(id: "shared", profile: profile)])
            case .sessionEvents: return Self.ownershipReplay(profile: "beta", stored: "shared")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        let records = try await client.list()
        #expect(records.count == 2)
        #expect(records.first { $0.agentIDs == ["alpha"] }?.isActive == false)
        #expect(records.first { $0.agentIDs == ["beta"] }?.isActive == true)
        let mappings = try client.activeSessionMappings()
        #expect(mappings.count == 1)
        #expect(mappings.first?.profileID == "beta")
        #expect(workspace.calls.filter { $0.operation == .nativeSessionActiveList }.count == 2)
        #expect(workspace.calls.filter { $0.operation == .nativeSessionActiveList }.allSatisfy { $0.payload.isEmpty })
        Self.expectReadOnlyDiscovery(workspace)
    }

    @Test func duplicateStoredKeysCanHaveIndependentlyProvenRuntimes() async throws {
        let workspace = try SessionWorkspaceStub()
        var beta = try #require(Self.activeSession(stored: "shared", status: "working").object)
        beta["id"] = .string("runtime-beta")
        workspace.activeSessions = [Self.activeSession(stored: "shared", status: "working"), .object(beta)]
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.ownershipProfiles()
            case .sessionsList:
                return Self.ownershipPage([Self.session(id: "shared", profile: try #require(payload["profile"]?.string))])
            case .sessionEvents:
                let runtime = try #require(payload["session_id"]?.string)
                return Self.ownershipReplay(profile: runtime == "runtime-beta" ? "beta" : "alpha", stored: "shared", runtime: runtime)
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        #expect(try await client.list().filter(\.isActive).count == 2)
        let mappings = try client.activeSessionMappings()
        #expect(Set(mappings.map(\.profileID)) == ["alpha", "beta"])
        #expect(Set(mappings.map(\.runtimeID)) == ["runtime-live", "runtime-beta"])
        Self.expectReadOnlyDiscovery(workspace)
    }

    @Test(arguments: ["missing-profile", "wrong-profile", "missing-key", "wrong-key", "wrong-runtime", "count", "sequence", "truncated", "conflicting-owner", "empty", "retired"])
    func unprovenReplayNeverPoisonsSavedRowsOrInventsDrafts(defect: String) async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.activeSessions = [Self.activeSession(stored: "shared", status: "working")]
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.ownershipProfiles()
            case .sessionsList: return Self.ownershipPage([])
            case .sessionEvents:
                var replay = Self.ownershipReplay(profile: "beta", stored: "shared")
                var events = try #require(replay["events"]?.array)
                var event = try #require(events[0].object)
                var info = try #require(event["payload"]?.object)
                switch defect {
                case "missing-profile": info["profile_name"] = nil
                case "wrong-profile": info["profile_name"] = .string("not-authorized")
                case "missing-key": info["stored_session_id"] = nil
                case "wrong-key": info["stored_session_id"] = .string("other")
                case "wrong-runtime": event["session_id"] = .string("other")
                case "count": replay["count"] = .integer(2)
                case "sequence": event["seq"] = .integer(2)
                case "truncated": replay["truncated"] = .boolean(true)
                case "conflicting-owner":
                    var conflicting = event
                    conflicting["seq"] = .integer(2)
                    conflicting["payload"] = .object(["profile_name": .string("alpha"), "stored_session_id": .string("shared")])
                    events.append(.object(conflicting))
                    replay["count"] = .integer(2); replay["latest_seq"] = .integer(2)
                case "retired": event["type"] = .string("session.reclaimed")
                default: break
                }
                event["payload"] = .object(info)
                events[0] = .object(event)
                if defect == "empty" { events = []; replay["count"] = .integer(0); replay["latest_seq"] = .integer(0) }
                replay["events"] = .array(events)
                return replay
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        // A REST match in only alpha is still not runtime ownership evidence.
        let replayHandler = workspace.handler
        workspace.handler = { operation, payload in
            if operation == .sessionsList {
                return Self.ownershipPage(payload["profile"] == .string("alpha") ? [Self.session(id: "shared")] : [])
            }
            return try await replayHandler(operation, payload)
        }
        let client = Self.client(workspace)
        let records = try await client.list()
        #expect(records.count == 1)
        #expect(records.first?.agentIDs == ["alpha"])
        #expect(records.first?.isActive == false)
        #expect(try client.activeSessionMappings().isEmpty)
        #expect(try client.attachedSession(try #require(records.first)) == nil)
        Self.expectReadOnlyDiscovery(workspace)
    }

    @Test func acknowledgedOwnIdleDraftSurvivesEmptyReplayAndCatalog() async throws {
        let workspace = try SessionWorkspaceStub()
        var active = try #require(Self.activeSession(stored: "ordinary", status: "idle", count: 0).object)
        active["id"] = .string("runtime")
        workspace.activeSessions = [.object(active)]
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.ownershipProfiles()
            case .sessionsList: return Self.ownershipPage([])
            case .sessionCreate:
                var response = Self.created(stored: "ordinary")
                response["info"] = .object(["profile_name": .string("alpha"), "model": .string("chosen-model"), "lazy": .boolean(false)])
                return response
            case .sessionEvents: return Self.ownershipEmptyReplay()
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, sink: { _ in })
        let created = try await client.createOrdinarySession(profileID: "alpha")
        let boundary = workspace.calls.count
        let records = try await client.list()
        #expect(records.map(\.id) == [created.record.id])
        let attached = try #require(try client.attachedSession(created.record))
        #expect(attached.coordinate == created.coordinate)
        #expect(attached.durability == .draft)
        #expect(attached.record.sessionRuntime == created.record.sessionRuntime)
        #expect(try client.activeSessionMappings().first?.profileID == "alpha")
        #expect(workspace.calls.filter { $0.operation == .sessionCreate }.count == 1)
        #expect(workspace.calls.dropFirst(boundary).allSatisfy { [.profilesList, .sessionsList, .nativeSessionActiveList, .sessionEvents].contains($0.operation) })
    }

    @Test(arguments: ["epoch", "owner", "gone", "changed-key"])
    func discoveryFenceRejectsChangedOwnershipCoordinates(change: String) async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.activeSessions = nil
        var inventoryReads = 0
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.ownershipProfiles()
            case .sessionsList: return Self.ownershipPage([])
            case .nativeSessionActiveList:
                inventoryReads += 1
                if inventoryReads == 2 {
                    if change == "epoch" { workspace.replayEpoch = "new-process" }
                    if change == "owner" { workspace.owner = nil }
                }
                return ["sessions": .array(inventoryReads == 2 && change == "gone" ? [] : [Self.activeSession(stored: inventoryReads == 2 && change == "changed-key" ? "other" : "shared", status: "working")])]
            case .sessionEvents:
                #expect(payload["session_id"] == .string("runtime-live"))
                return Self.ownershipReplay(profile: "beta", stored: "shared")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        if change == "owner" {
            await #expect(throws: WorkspaceClientError.ownerChanged) { try await client.list() }
        } else {
            #expect(try await client.list().isEmpty)
            #expect(try client.activeSessionMappings().isEmpty)
        }
        Self.expectReadOnlyDiscovery(workspace)
    }

    @Test(arguments: ["starting", "idle"])
    func replayProvenForeignDraftDoesNotClaimOnlyPersistedProfile(status: String) async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.activeSessions = [Self.activeSession(stored: "shared", status: status, count: 0)]
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.ownershipProfiles()
            case .sessionsList:
                return Self.ownershipPage(payload["profile"] == .string("alpha") ? [Self.session(id: "shared")] : [])
            case .sessionEvents: return Self.ownershipReplay(profile: "beta", stored: "shared")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        let rows = try await client.list()
        let saved = try #require(rows.first { $0.agentIDs == ["alpha"] })
        #expect(!saved.isActive)
        #expect(try client.attachedSession(saved) == nil)
        if status == "starting" {
            let draft = try #require(rows.first { $0.agentIDs == ["beta"] })
            let attached = try #require(try client.attachedSession(draft))
            #expect(attached.durability == .draft)
            #expect(!draft.hasAcceptedMessage)
            #expect(draft.items.isEmpty)
            #expect(attached.coordinate.runtimeSessionID == "runtime-live")
        } else {
            #expect(rows.count == 1)
            #expect(try client.activeSessionMappings().isEmpty)
        }
        Self.expectReadOnlyDiscovery(workspace)
    }

    @Test func duplicateRuntimeSnapshotDegradesWithoutDiscardingSavedRows() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.activeSessions = [Self.activeSession(stored: "shared", status: "working"),
                                    Self.activeSession(stored: "other", status: "working")]
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionsList: return Self.ownershipPage([Self.session(id: "shared")])
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        let rows = try await client.list()
        #expect(rows.count == 1)
        #expect(rows.first?.isActive == false)
        #expect(try client.activeSessionMappings().isEmpty)
        Self.expectReadOnlyDiscovery(workspace)
    }

    @Test(arguments: [false, true])
    func retainedReceiptSurvivesReadFailureButNotAnObservedEpochChange(changedEpoch: Bool) async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionCreate: return Self.created(stored: "ordinary")
            case .sessionsList: return Self.ownershipPage([])
            case .nativeSessionActiveList: throw WorkspaceClientError.invalidResponse
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, sink: { _ in })
        let draft = try await client.createOrdinarySession(profileID: "alpha")
        workspace.activeSessions = nil
        if changedEpoch { workspace.replayEpoch = "new-process" }
        let rows = try await client.list()
        #expect(rows.map(\.id) == [draft.record.id])
        #expect(try client.activeSessionMappings().isEmpty == changedEpoch)
        #expect((try client.attachedSession(draft.record) == nil) == changedEpoch)
        #expect(try client.pendingCreation(profileID: "alpha")?.phase == .complete)
        #expect(workspace.calls.filter { $0.operation == .sessionCreate }.count == 1)
    }

    @Test func newerCreateReceiptWinsOverSuspendedDiscovery() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.activeSessions = [Self.activeSession(stored: "ordinary", status: "working")]
        var client: DirectHermesSessionCatalogClient!
        var created: DirectHermesResolvedSession?
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionsList: return Self.ownershipPage([])
            case .sessionCreate: return Self.created(stored: "ordinary")
            case .sessionEvents:
                // Reenter while list is awaiting runtime ownership evidence.
                created = try await client.createOrdinarySession(profileID: "alpha")
                return Self.ownershipReplay(profile: "alpha", stored: "ordinary")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        client = Self.client(workspace, sink: { _ in })
        let rows = try await client.list()
        let draft = try #require(created)
        #expect(rows.map(\.id) == [draft.record.id])
        #expect(try client.coordinate(for: draft.record.id).runtimeSessionID == "runtime")
        #expect(try client.activeSessionMappings().map(\.runtimeID) == ["runtime"])
        #expect(workspace.calls.filter { $0.operation == .sessionCreate }.count == 1)
    }

    @Test(arguments: [1, 2])
    func optionalEpochFailureDoesNotRevokeAcknowledgedActivation(failingRead: Int) async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionCreate: return Self.created(stored: "ordinary")
            case .sessionActivate: return Self.attached(stored: "ordinary")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, sink: { _ in })
        let draft = try await client.createOrdinarySession(profileID: "alpha")
        var reads = 0
        workspace.epochHandler = {
            reads += 1
            if reads == failingRead { throw WorkspaceClientError.transportUnavailable }
            return Self.ownershipEmptyReplay()
        }
        let resolved = try? await client.resolveSession(draft.record)
        #expect(resolved?.coordinate.runtimeSessionID == "runtime")
        #expect(try client.attachedSession(draft.record)?.coordinate.runtimeSessionID == "runtime")
        #expect(try client.activeSessionMappings().map(\.runtimeID) == ["runtime"])
        #expect(workspace.calls.filter { $0.operation == .sessionActivate }.count == 1)
        #expect(!workspace.calls.contains { $0.operation == .sessionResume })
    }

    @Test func canonicalActivationBindsCatalogChatWithStoredSessionID() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionCreate: return Self.created(stored: "ordinary")
            case .sessionActivate:
                // Exact Hermes 1 CanonicalSnapshot identity: the canonical
                // response has stored_session_id, not the legacy session_key.
                return [
                    "session_id": .string("runtime"),
                    "stored_session_id": .string("ordinary"),
                    "messages": .array([.object([
                        "role": .string("user"), "text": .string("Hello Hermes"),
                        "row_id": .integer(1), "timestamp": .number(1_797_000_000),
                    ])]),
                    "message_count": .integer(1), "running": .boolean(false),
                    "authority_epoch": .integer(7), "replay_epoch": .string("fixture-process"),
                    "last_sequence": .integer(0), "subscription_id": .string("subscription"),
                    "revision": .integer(3), "execution_generation": .integer(2),
                    "pending": .array([]), "prompts": .array([]),
                    "info": .object([
                        "desktop_protocol": .string("hermes-gateway-v1"),
                        "profile_id": .string("alpha"), "profile_name": .string("alpha"),
                        "model": .string("model"),
                    ]),
                ]
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, sink: { _ in })
        let draft = try await client.createOrdinarySession(profileID: "alpha")
        let resolved = try await client.resolveSession(draft.record)
        #expect(resolved.coordinate.storedSessionID == "ordinary")
        #expect(resolved.coordinate.runtimeSessionID == "runtime")
        #expect(workspace.calls.contains { $0.operation == .sessionActivate })
    }

    @Test(arguments: [1, 2])
    func oneAvailableEpochKeepsNewReceiptUsable(failingRead: Int) async throws {
        let workspace = try SessionWorkspaceStub()
        var reads = 0
        workspace.epochHandler = {
            reads += 1
            if reads == failingRead { throw WorkspaceClientError.transportUnavailable }
            return Self.ownershipEmptyReplay()
        }
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionCreate: return Self.created(stored: "ordinary")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, sink: { _ in })
        let draft = try await client.createOrdinarySession(profileID: "alpha")
        #expect(try client.attachedSession(draft.record)?.coordinate.runtimeSessionID == "runtime")
        #expect(try client.activeSessionMappings().map(\.runtimeID) == ["runtime"])
        #expect(workspace.calls.filter { $0.operation == .sessionCreate }.count == 1)
    }

    @Test func explicitReattachmentRevokesOnlyExactRuntimeThenResumesDurableSession() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionCreate: return Self.created(stored: "ordinary")
            case .sessionResume:
                #expect(payload["profile"] == .string("alpha"))
                #expect(payload["session_id"] == .string("ordinary"))
                var reply = Self.attached(stored: "ordinary")
                reply["session_id"] = .string("replacement-runtime")
                return reply
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, sink: { _ in })
        let draft = try await client.createOrdinarySession(profileID: "alpha")
        #expect(throws: WorkspaceClientError.ownerChanged) {
            try client.invalidateRuntimeBinding(draft.record, runtimeID: "unrelated-runtime")
        }
        #expect(try client.attachedSession(draft.record) != nil)
        try client.invalidateRuntimeBinding(draft.record, runtimeID: "runtime")
        #expect(try client.attachedSession(draft.record) == nil)
        workspace.replayEpoch = "replacement-process"
        let recovered = try await client.resolveSession(draft.record)
        #expect(recovered.record.id == draft.record.id)
        #expect(recovered.coordinate.storedSessionID == "ordinary")
        #expect(recovered.coordinate.runtimeSessionID == "replacement-runtime")
        #expect(try client.activeSessionMappings().map(\.runtimeID) == ["replacement-runtime"])
        #expect(workspace.calls.filter { $0.operation == .sessionResume }.count == 1)
        #expect(!workspace.calls.contains { $0.operation == .sessionActivate })
    }

    @Test func suspendedDiscoveryDoesNotResurrectRevokedReceipt() async throws {
        let workspace = try SessionWorkspaceStub()
        var active = try #require(Self.activeSession(stored: "ordinary", status: "idle").object)
        active["id"] = .string("runtime")
        workspace.activeSessions = [.object(active)]
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionCreate: return Self.created(stored: "ordinary")
            case .sessionsList: return Self.ownershipPage([Self.session(id: "ordinary")])
            case .sessionActivate: return Self.attached(stored: "compressed-successor")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, sink: { _ in })
        let draft = try await client.createOrdinarySession(profileID: "alpha")
        var reads = 0
        var observedRevocation = false
        workspace.epochHandler = {
            reads += 1
            if reads == 2 {
                await #expect(throws: WorkspaceClientError.invalidResponse) {
                    try await client.resolveSession(draft.record)
                }
                observedRevocation = try client.activeSessionMappings().isEmpty
            }
            return Self.ownershipEmptyReplay()
        }
        let rows = try await client.list()
        #expect(observedRevocation)
        #expect(rows.map(\.id) == [draft.record.id], "The local draft survives, not its revoked attachment")
        #expect(try client.attachedSession(draft.record) == nil)
        #expect(try client.activeSessionMappings().isEmpty)
    }

    @Test func olderInventoryCannotRevokeNewerAcknowledgedReceipt() async throws {
        let workspace = try SessionWorkspaceStub()
        var client: DirectHermesSessionCatalogClient!
        var draft: DirectHermesResolvedSession?
        var active = try #require(Self.activeSession(stored: "obsolete-key", status: "idle").object)
        active["id"] = .string("runtime")
        workspace.activeSessions = nil
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionCreate: return Self.created(stored: "ordinary")
            case .sessionActivate: return Self.attached(stored: "ordinary")
            case .sessionsList: return Self.ownershipPage([])
            case .nativeSessionActiveList:
                _ = try await client.resolveSession(try #require(draft).record)
                return ["sessions": .array([.object(active)])]
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        client = Self.client(workspace, sink: { _ in })
        draft = try await client.createOrdinarySession(profileID: "alpha")
        let record = try #require(draft).record
        let rows = try await client.list()
        #expect(rows.map(\.id) == [record.id])
        #expect(try client.attachedSession(record)?.coordinate.runtimeSessionID == "runtime")
        #expect(try client.activeSessionMappings().map(\.sessionKey) == ["ordinary"])
    }

    @Test func contradictoryActivationEchoInvalidatesRatherThanLaundersReceipt() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionCreate: return Self.created(stored: "ordinary")
            case .sessionActivate: return Self.attached(stored: "ordinary", profile: "beta")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, sink: { _ in })
        let draft = try await client.createOrdinarySession(profileID: "alpha")
        await #expect(throws: WorkspaceClientError.invalidResponse) { try await client.resolveSession(draft.record) }
        #expect(try client.activeSessionMappings().isEmpty)
        #expect(try client.attachedSession(draft.record) == nil)
        #expect(try client.pendingCreation(profileID: "alpha")?.phase == .complete)
        #expect(!workspace.calls.contains { $0.operation == .sessionResume || $0.operation == .sessionDetail })
    }

    @Test func processGlobalActiveRouteDoesNotRequireGuessedProfile() throws {
        #expect(try DirectHermesWorkspaceClient.route(.nativeSessionActiveList, payload: [:]) == .rpc("session.active_list", [:]))
    }

    static func ownershipProfiles(reversed: Bool = false) -> [String: BighelpJSONValue] {
        let names = reversed ? ["beta", "alpha"] : ["alpha", "beta"]
        return ["profiles": .array(names.map { .object(["name": .string($0), "display_name": .string($0), "canonical_session": .null]) })]
    }

    static func ownershipPage(_ rows: [BighelpJSONValue]) -> [String: BighelpJSONValue] {
        ["sessions": .array(rows), "total": .integer(rows.count), "offset": .integer(0), "limit": .integer(100)]
    }

    static func ownershipEmptyReplay(epoch: String = "fixture-process") -> [String: BighelpJSONValue] {
        ["events": .array([]), "count": .integer(0), "latest_seq": .integer(0), "truncated": .boolean(false), "epoch": .string(epoch), "open_requests": .array([])]
    }

    static func ownershipReplay(profile: String, stored: String, runtime: String = "runtime-live") -> [String: BighelpJSONValue] {
        ["events": .array([.object(["type": .string("session.info"), "session_id": .string(runtime), "seq": .integer(1),
                                    "payload": .object(["profile_name": .string(profile), "stored_session_id": .string(stored)])])]),
         "count": .integer(1), "latest_seq": .integer(1), "truncated": .boolean(false), "epoch": .string("fixture-process"),
         // These are data, never requests to answer or dispatch during discovery.
         "open_requests": .array([.object(["id": .string("do-not-answer")])])]
    }

    static func expectReadOnlyDiscovery(_ workspace: SessionWorkspaceStub) {
        #expect(workspace.calls.allSatisfy { [.profilesList, .sessionsList, .nativeSessionActiveList, .sessionEvents].contains($0.operation) })
    }

    @Test(arguments: ["idle", "starting", "waiting", "working", "streaming", "resuming"])
    func unopenedSavedSessionUsesReplayProvenLiveStatus(status: String) async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.activeSessions = nil
        workspace.handler = { operation, payload in
            if operation.rawValue == "session.active_list" {
                #expect(payload.isEmpty)
                return ["sessions": .array([Self.activeSession(stored: "saved-live", status: status)])]
            }
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionsList:
                var row = try #require(Self.session(id: "saved-live").object)
                row["pinned"] = .boolean(true)
                return ["sessions": .array([.object(row)]), "total": .integer(1),
                        "offset": .integer(0), "limit": .integer(100)]
            case .sessionEvents: return Self.ownershipReplay(profile: "alpha", stored: "saved-live")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        let record = try #require(try await client.list().first)
        #expect(record.isActive == (status != "idle"))
        #expect(record.isPinned)
        #expect(record.items.isEmpty)
        #expect(record.catalogPreview == "A real preview")
        #expect(record.remoteStoredID == "saved-live")
        #expect(workspace.calls.filter { $0.operation.rawValue == "session.active_list" }.count == 2)
        #expect(!workspace.calls.contains { $0.operation.rawValue == "session.status" })
        if status != "idle" {
            let attached = try #require(try client.attachedSession(record))
            #expect(attached.coordinate.runtimeSessionID == "runtime-live")
        }
    }

    /// Hermes stamps an open session "last active: now" when it's resumed, without any new message.
    /// Only real work moves a saved chat up the list; otherwise several chats opened at once all
    /// showed the same recent time (Hermes Desktop shows the saved one).
    @Test(arguments: ["idle", "working"])
    func anOpenedChatKeepsItsSavedTimeUntilItWorks(status: String) async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.activeSessions = nil
        workspace.handler = { operation, _ in
            if operation.rawValue == "session.active_list" {
                return ["sessions": .array([Self.activeSession(stored: "saved-live", status: status)])]
            }
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionsList:
                return ["sessions": .array([Self.session(id: "saved-live")]), "total": .integer(1),
                        "offset": .integer(0), "limit": .integer(100)]
            case .sessionEvents: return Self.ownershipReplay(profile: "alpha", stored: "saved-live")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let record = try #require(try await Self.client(workspace).list().first)
        #expect(record.updatedAt == Date(timeIntervalSince1970: status == "idle" ? 2 : 3))
    }

    @Test func liveSessionBeforeItsFirstSavedMessageAppearsWithoutHydratingChat() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.activeSessions = [Self.activeSession(stored: "remote-new", status: "streaming", count: 0)]
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionEvents: return Self.ownershipReplay(profile: "alpha", stored: "remote-new")
            case .sessionsList: return ["sessions": .array([]), "total": .integer(0),
                                       "offset": .integer(0), "limit": .integer(100)]
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        let record = try #require(try await client.list().first)
        #expect(record.isActive)
        #expect(!record.hasAcceptedMessage)
        #expect(record.items.isEmpty)
        #expect(record.remoteStoredID == "remote-new")
        let attached = try #require(try client.attachedSession(record))
        #expect(attached.coordinate.runtimeSessionID == "runtime-live")
        #expect(!workspace.calls.contains { $0.operation == .sessionResume || $0.operation == .sessionHistory })
    }

    @Test func newChatReusesLoadedProfileWithoutAnotherDiscoveryRequest() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: Self.profiles()
            case .sessionsList: ["sessions": .array([]), "total": .integer(0),
                                 "offset": .integer(0), "limit": .integer(100)]
            case .sessionCreate: Self.created(stored: "ordinary")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, sink: { _ in })
        _ = try await client.list()
        let count = workspace.calls.filter { $0.operation == .profilesList }.count
        let created = try await client.createOrdinarySession(profileID: "alpha")
        #expect(workspace.calls.filter { $0.operation == .profilesList }.count == count)
        #expect(workspace.calls.filter { $0.operation == .sessionCreate }.count == 1)
        let beforeAttach = workspace.calls.count
        let resolved = try client.attachedSession(created.record)
        let attached = try #require(resolved)
        #expect(attached.coordinate == created.coordinate)
        #expect(workspace.calls.count == beforeAttach)
        workspace.owner = nil
        #expect(throws: WorkspaceClientError.self) { try client.attachedSession(created.record) }
    }

    @Test func pagedCatalogUsesProfileScopeAndNeverFabricatesPreviewMessagesOrRunningState() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            if operation == .profilesList { return Self.profiles() }
            #expect(operation == .sessionsList)
            #expect(payload["profile"] == .string("alpha"))
            #expect(payload["limit"] == .integer(100))
            let offset = try #require(payload["offset"]?.integer)
            let count = offset == 0 ? 100 : 1
            return ["sessions": .array((offset..<(offset + count)).map { Self.session(id: "s-\($0)") }),
                    "total": .integer(101), "offset": .integer(offset), "limit": .integer(100)]
        }
        let client = Self.client(workspace)
        let records = try await client.list()
        #expect(records.count == 101)
        #expect(records.allSatisfy { $0.items.isEmpty && !$0.isActive })
        #expect(records.first?.catalogPreview == "A real preview")
        #expect(records.first?.remoteStoredID == "s-0")
        let decoded = try DirectHermesSessionIdentity.decode(records[0].id, owner: workspace.owner!)
        #expect(decoded.profileID == "alpha")
        #expect(decoded.anchorID == "s-0")
        #expect(workspace.calls.filter { $0.operation == .sessionsList }.count == 2)
    }

    /// A computer that lists more chats than the app holds showed none of them: the list read ended
    /// in an error (#1001). It now keeps the newest and says nothing is wrong.
    @Test(.timeLimit(.minutes(2)))
    func aComputerWithMoreChatsThanTheAppHoldsListsItsNewest() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            if operation == .profilesList { return Self.profiles() }
            let offset = try #require(payload["offset"]?.integer)
            return ["sessions": .array((offset..<(offset + 100)).map { Self.session(id: "s-\($0)") }),
                    "total": .integer(13_500), "offset": .integer(offset), "limit": .integer(100)]
        }
        let records = try await Self.client(workspace).list()
        #expect(records.count == DirectHermesSessionCatalogClient.listCapacity)
        #expect(records.first?.remoteStoredID == "s-0", "Hermes lists the newest first.")
        let pages = workspace.calls.filter { $0.operation == .sessionsList }.compactMap { $0.payload["offset"]?.integer }
        #expect(pages.allSatisfy { $0 < DirectHermesSessionCatalogClient.listCapacity }, "No page past the last one kept is read.")
    }

    @Test func profilesShareTheListWhenTheirChatsDoNotAllFit() {
        typealias Client = DirectHermesSessionCatalogClient
        #expect(Client.listQuotas(totals: [300, 40, 6_000], capacity: 9_000) == [300, 40, 6_000], "Everything fits.")
        #expect(Client.listQuotas(totals: [100, 20_000, 30_000], capacity: 9_000) == [100, 4_450, 4_450])
        #expect(Client.listQuotas(totals: [nil, 100], capacity: 9_000) == [8_900, 100], "No count: what is left.")
        #expect(Client.listQuotas(totals: [], capacity: 9_000).isEmpty)
    }

    /// A scheduled task makes a chat for each run. The list leaves them out, as Hermes Desktop's
    /// recent chats do, until the person turns on Show Scheduled Runs.
    @Test(arguments: [false, true])
    func scheduledRunsStayOutOfTheListUntilAskedFor(asked: Bool) async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, _ in
            if operation == .profilesList { return Self.profiles() }
            return ["sessions": .array([Self.session(id: "s-0")]), "total": .integer(1), "offset": .integer(0),
                    "limit": .integer(100)]
        }
        let client = DirectHermesSessionCatalogClient(workspace: workspace, owner: workspace.owner!,
                                                      currentOwner: { workspace.owner }, listsScheduledRuns: { asked })
        #expect(try await client.list().count == 1)
        let excluded = workspace.calls.first { $0.operation == .sessionsList }?.payload["exclude_sources"]
        #expect(excluded == .string(asked ? "tool,kanban,bot_room" : "tool,kanban,bot_room,cron"))
        #expect(workspace.calls.contains { $0.operation == .nativeSessionActiveList },
                "The app's own list still finds the sessions that are working now.")
    }

    /// Kanban workers' chats stay out the same way, until the Bots or Chats view asks for them (#1143).
    @Test(arguments: [(false, false), (false, true), (true, true)])
    func kanbanWorkersStayOutOfTheListUntilAskedFor(scheduled: Bool, kanban: Bool) async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, _ in
            if operation == .profilesList { return Self.profiles() }
            return ["sessions": .array([Self.session(id: "s-0")]), "total": .integer(1), "offset": .integer(0),
                    "limit": .integer(100)]
        }
        let client = DirectHermesSessionCatalogClient(
            workspace: workspace, owner: workspace.owner!, currentOwner: { workspace.owner },
            listsScheduledRuns: { scheduled }, listsKanbanWorkers: { kanban })
        #expect(try await client.list().count == 1)
        let excluded = workspace.calls.first { $0.operation == .sessionsList }?.payload["exclude_sources"]?.string
        #expect(excluded?.split(separator: ",").contains("kanban") == !kanban)
        #expect(excluded?.split(separator: ",").contains("cron") == !scheduled)
        #expect(workspace.calls.contains { $0.operation == .nativeSessionActiveList })
    }

    /// Hermes 0.21.x `/api/sessions` (#215): no `has_more`, and pinned sessions back-filled onto
    /// every page past the limit, so a pinned row repeats. More than 100 sessions must still list.
    @Test func pinnedRowsRepeatOnEveryStockHermesPage() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            if operation == .profilesList { return Self.profiles() }
            let offset = try #require(payload["offset"]?.integer)
            // s-120 is pinned: it comes back-filled on page one and in its place on page two.
            let page = (offset..<min(offset + 100, 150)).map { Self.session(id: "s-\($0)", pinned: $0 == 120) }
            // Hermes' list_sessions_rich(include_pinned=True): the pin is added when the page missed it.
            let pinned = offset == 100 ? [] : [Self.session(id: "s-120", pinned: true)]
            return ["sessions": .array(page + pinned), "total": .integer(150), "offset": .integer(offset),
                    "limit": .integer(100)]
        }
        let records = try await Self.client(workspace).list()
        #expect(records.count == 150)
        #expect(Set(records.compactMap(\.remoteStoredID)).count == 150)
        #expect(workspace.calls.filter { $0.operation == .sessionsList }.count == 2, "total says when to stop")
    }

    @Test func catalogRehydratesProjectAssociationFromAuthoritativeSessionCWD() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList:
                return Self.profiles()
            case .sessionsList:
                return ["sessions": .array([
                    Self.session(id: "assigned", cwd: "/workspace"),
                    Self.session(id: "same-cwd", cwd: "/workspace"),
                ]), "total": .integer(2), "offset": .integer(0), "limit": .integer(100)]
            case .projectsForCwd:
                #expect(payload == ["profile": .string("alpha"), "cwd": .string("/workspace")])
                return ["cwd": .string("/workspace"), "project": .object(Self.project(id: "loopdy", name: "bighelp"))]
            default:
                throw WorkspaceClientError.invalidRequest
            }
        }

        let records = try await Self.client(workspace).list()

        #expect(records.count == 2)
        #expect(records.allSatisfy { $0.workspaceID == "loopdy" && $0.workspaceName == "bighelp" })
        #expect(workspace.calls.filter { $0.operation == .projectsForCwd }.count == 1)
    }

    /// One chat in a Windows folder used to fail the whole list (#563). Hermes names the folder
    /// its own way (`D:\…`) whichever way it was sent.
    @Test func catalogListsChatsInWindowsFoldersWithTheirProject() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList:
                return Self.profiles()
            case .sessionsList:
                return ["sessions": .array([
                    Self.session(id: "drive", cwd: #"D:\Projects\notes"#),
                    Self.session(id: "forward", cwd: "D:/Projects/notes"),
                ]), "total": .integer(2), "offset": .integer(0), "limit": .integer(100)]
            case .projectsForCwd:
                return ["cwd": .string(#"D:\Projects\notes"#), "project": .object(Self.project(id: "notes", name: "Notes"))]
            default:
                throw WorkspaceClientError.invalidRequest
            }
        }

        let records = try await Self.client(workspace).list()

        #expect(records.count == 2)
        #expect(records.allSatisfy { $0.workspaceID == "notes" })
    }

    @Test func catalogKeepsSessionUnassignedWhenHermesProjectReadbackIsNull() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList:
                return Self.profiles()
            case .sessionsList:
                return ["sessions": .array([Self.session(id: "unassigned", cwd: "/outside")]),
                        "total": .integer(1), "offset": .integer(0), "limit": .integer(100)]
            case .projectsForCwd:
                return ["cwd": .string("/outside"), "project": .null]
            default:
                throw WorkspaceClientError.invalidRequest
            }
        }

        let records = try await Self.client(workspace).list()

        #expect(records.count == 1)
        #expect(records[0].workspaceID == nil)
        #expect(records[0].workspaceName == nil)
    }

    @Test func staleSessionCWDDoesNotDiscardValidProjectAssignments() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList:
                return Self.profiles()
            case .sessionsList:
                return ["sessions": .array([
                    Self.session(id: "stale", cwd: "/deleted-worktree"),
                    Self.session(id: "assigned", cwd: "/workspace"),
                ]), "total": .integer(2), "offset": .integer(0), "limit": .integer(100)]
            case .projectsForCwd:
                let cwd = try #require(payload["cwd"]?.string)
                if cwd == "/deleted-worktree" {
                    return ["cwd": .string("/current-launch-dir"),
                            "project": .object(Self.project(id: "wrong-fallback", name: "Wrong fallback"))]
                }
                return ["cwd": .string(cwd), "project": .object(Self.project(id: "loopdy", name: "bighelp"))]
            default:
                throw WorkspaceClientError.invalidRequest
            }
        }

        let records = try await Self.client(workspace).list()

        #expect(records.count == 2)
        #expect(records.first(where: { $0.remoteStoredID == "stale" })?.workspaceID == nil)
        #expect(records.first(where: { $0.remoteStoredID == "assigned" })?.workspaceID == "loopdy")
    }

    @Test func exactUTF8IdentitiesAndColdAnchorsDoNotAlias() throws {
        let owner = try SessionWorkspaceStub().owner!
        let composed = try DirectHermesSessionIdentity.appID(owner: owner, profileID: "\u{00E9}", anchorID: "native:id")
        let decomposed = try DirectHermesSessionIdentity.appID(owner: owner, profileID: "e\u{0301}", anchorID: "native:id")
        #expect(composed != decomposed)
        #expect(try DirectHermesSessionIdentity.decode(composed, owner: owner).anchorID == "native:id")
        #expect(throws: WorkspaceClientError.invalidRequest) {
            try DirectHermesSessionIdentity.decode(composed + "=", owner: owner)
        }
        let foreign = WorkspaceOwner(authority: try .fixture(id: "foreign"),
                                     authenticationGeneration: UUID(), connectionGeneration: UUID())
        #expect(throws: WorkspaceClientError.invalidRequest) {
            try DirectHermesSessionIdentity.decode(composed, owner: foreign)
        }
    }

    private static func openClawWorkspace() throws -> SessionWorkspaceStub {
        let workspace = try SessionWorkspaceStub()
        workspace.owner = WorkspaceOwner(
            authority: try .direct(endpointIdentity: "https://gateway.example", providerID: "openclaw", userID: "device"),
            authenticationGeneration: UUID(), connectionGeneration: UUID())
        return workspace
    }

    private static func gatewayRow(_ id: String, title: String, main: Bool) -> BighelpJSONValue {
        .object(["id": .string(id), "profile": .string("alpha"), "title": .string(title),
                 "openclaw_main": .boolean(main), "started_at": .number(1), "source": .string("bighelp"),
                 "unread": .boolean(true)])
    }

    private static func gatewayReceipt(_ id: String, main: Bool) -> [String: BighelpJSONValue] {
        ["session_id": .string(id), "stored_session_id": .string(id), "session_key": .string(id),
         "messages": .array([]), "message_count": .integer(0),
         "info": .object(["profile_name": .string("alpha"), "stored_session_id": .string(id),
                          "openclaw_main": .boolean(main)])]
    }

    @Test func openClawMainOwnsHistoryAndIdentityAcrossRefreshAndReconnect() async throws {
        let workspace = try Self.openClawWorkspace()
        let main = Self.gatewayRow("tip", title: "Main Chat", main: true)
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList:
                return ["profiles": .array([.object(["name": .string("alpha"), "canonical_session": main])])]
            case .sessionsList:
                return Self.ownershipPage([Self.gatewayRow("legacy", title: "Bot Chat", main: false),
                                           Self.gatewayRow("decoy", title: "Main Chat", main: false), main])
            case .nativeSessionList:
                #expect(payload == ["profile": .string("alpha"), "openclaw_main": .boolean(true)])
                return ["sessions": .array([main])]
            case .sessionResume:
                #expect(payload["session_id"] == .string("tip"))
                return Self.gatewayReceipt("tip", main: true)
            case .sessionHistory:
                #expect(payload["session_id"] == .string("tip"))
                let row = DirectHermesHistoryProjectionTests.row(id: 1, role: "user", content: .string("Plan a walk"))
                return DirectHermesHistoryProjectionTests.page([row], offset: 0, limit: 40, order: "latest")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let listed = try await Self.client(workspace).list()
        let saved = try JSONDecoder().decode([SessionRecord].self, from: JSONEncoder().encode(listed))
        #expect(saved.count == 3)
        #expect(!saved.contains { $0.isBotChat || $0.summary.isBotChat })
        #expect(saved.filter(\.isPrimaryChat).compactMap(\.remoteStoredID) == ["tip"])
        #expect(SimpleBotsReadState.botChat("alpha", in: saved)?.remoteStoredID == "tip")
        let client = Self.client(workspace)
        guard case .resolved(let chat) = try await client.resolveCanonicalChat(profileID: "alpha", previouslyKnownID: "legacy") else {
            Issue.record("Expected the native Main session")
            return
        }
        #expect(chat.record.id == saved.first(where: { $0.isMainChat })?.id)
        #expect(chat.coordinate.runtimeSessionID == "tip")
        let record = try await client.hydratePage(chat.record, offset: nil, turnLimit: 1).record
        #expect(record.summary.isMainChat && record.title == "Main Chat")
        #expect(record.items.count == 1)
        let before = workspace.calls.count
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            try await client.rename(record, title: "Walking")
        }
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) { try await client.archive(record) }
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) { try await client.deleteNativeRow(record) }
        #expect(workspace.calls.count == before)
        #expect(!workspace.calls.contains { $0.operation == .sessionCreate || $0.operation == .sessionTitle })
    }

    @Test func installingMainBeforeListRefreshKeepsLegacyDraftAndDoesNotClaimGroups() throws {
        let legacy = SessionRecord(id: "legacy", kind: .direct, agentIDs: ["alpha"], title: "Bot Chat",
                                   draft: "Weekend plan", isUnread: true)
        let group = SessionRecord(id: "group", kind: .botMode, agentIDs: ["alpha", "beta"], title: "Main Chat")
        let main = SessionRecord(id: "native", kind: .direct, agentIDs: ["alpha"], title: "Main Chat",
                                 openClawMain: true, isUnread: false)
        let catalog = SessionCatalogStore(client: Self.client(try Self.openClawWorkspace()), records: [legacy, group])
        #expect(legacy.isBotChat && !legacy.isMainChat)
        try catalog.installWorkspaceRecord(main, ownerIsCurrent: { true })
        #expect(catalog.session(id: "legacy")?.draft == legacy.draft)
        #expect(catalog.session(id: "legacy")?.isPrimaryChat == false)
        #expect(catalog.session(id: "group")?.isPrimaryChat == false)
        #expect(SimpleBotsReadState.botChat("alpha", in: catalog.records)?.id == main.id)
    }

    @Test func mainRequestIsExclusiveToTheOpenClawAdapter() throws {
        let request: [String: BighelpJSONValue] = ["profile": .string("alpha"), "openclaw_main": .boolean(true)]
        for operation in [WorkspaceOperation.sessionCreate, .nativeSessionList] {
            #expect(throws: WorkspaceClientError.invalidRequest) {
                try DirectHermesWorkspaceClient.route(operation, payload: request)
            }
            var mixed = request
            mixed["title"] = .string("Main Chat")
            #expect(throws: WorkspaceClientError.invalidRequest) {
                try DirectHermesWorkspaceClient.route(operation, payload: mixed, openClaw: true)
            }
        }
    }

    @Test func openClawNeverResumesLegacyCreationAndKeepsAnExplicitNewChatSeparate() async throws {
        let workspace = try Self.openClawWorkspace()
        let owner = try #require(workspace.owner)
        let client = Self.client(workspace, folder: { _ in "/project" }, sink: { _ in })
        try client.restoreCreationState(.init(
            schemaVersion: 1, intentID: UUID().uuidString, scopeID: owner.cacheScopeID, profileID: "alpha",
            purpose: .firstCanonical, connectionGeneration: owner.connectionGeneration,
            phase: .canonicalResolved, canonicalRegistryID: "legacy"))
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .nativeSessionList:
                #expect(payload == ["profile": .string("alpha"), "openclaw_main": .boolean(true)])
                return ["sessions": .array([])]
            case .sessionCreate:
                if payload["openclaw_main"] == .boolean(true) {
                    #expect(payload["title"] == nil && payload["hidden"] == nil && payload["cwd"] == nil)
                    return Self.gatewayReceipt("main", main: true)
                }
                #expect(payload["title"] == nil)
                var receipt = Self.gatewayReceipt("ordinary", main: false)
                receipt["info"] = .object(["profile_name": .string("alpha"), "cwd": .string("/project"),
                                           "openclaw_main": .boolean(false)])
                return receipt
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        #expect(try await client.resolveCanonicalChat(profileID: "alpha") == .notCreated(profileID: "alpha"))
        let main = try await client.createFirstCanonicalChat(profileID: "alpha")
        let separate = try await client.createOrdinarySession(profileID: "alpha")
        #expect(main.record.isMainChat && main.record.remoteStoredID == "main")
        #expect(!separate.record.isPrimaryChat && separate.record.remoteStoredID == "ordinary")
        #expect(workspace.calls.filter { $0.operation == .sessionCreate }.count == 2)
        #expect(!workspace.calls.contains { $0.operation == .sessionTitle || $0.operation == .sessionResume })
    }

    @Test(arguments: ["unverified", "replaced", "history"])
    func openClawRejectsUnverifiedMainOrChangedPhysicalSession(failure: String) async throws {
        let workspace = try Self.openClawWorkspace()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .nativeSessionList:
                return ["sessions": .array([Self.gatewayRow("native", title: "Main Chat", main: true)])]
            case .sessionResume:
                return Self.gatewayReceipt(failure == "replaced" ? "legacy" : "native", main: failure != "unverified")
            case .sessionHistory:
                #expect(payload["session_id"] == .string("native"))
                return DirectHermesHistoryProjectionTests.page([], offset: 0, limit: 40, order: "latest")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        await #expect(throws: WorkspaceClientError.invalidResponse) {
            if case .resolved(let chat) = try await client.resolveCanonicalChat(profileID: "alpha") {
                #expect(failure == "history")
                _ = try await client.hydratePage(chat.record, offset: nil, turnLimit: 1)
            }
        }
        #expect(!workspace.calls.contains { $0.operation == .sessionCreate })
    }

    @Test func canonicalRegistryIDResumesExactlyAndKnownRuntimeActivatesWithoutCreation() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles(canonical: "root", resolved: "tip")
            case .sessionResume:
                #expect(payload == ["profile": .string("alpha"), "session_id": .string("root"),
                                    "defer_history": .boolean(true), "omit_messages": .boolean(true),
                                    "source": .string("bighelp")])
                return Self.attached(stored: "tip")
            case .sessionActivate:
                #expect(payload["session_id"] == .string("runtime"))
                #expect(payload["profile"] == .string("alpha"))
                #expect(payload["omit_messages"] == .boolean(true))
                return Self.attached(stored: "tip")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        guard case .resolved(let first) = try await client.resolveCanonicalChat(profileID: "alpha") else {
            Issue.record("Expected the registered canonical session")
            return
        }
        #expect(first.coordinate.storedSessionID == "tip")
        #expect(first.coordinate.runtimeSessionID == "runtime")
        #expect(first.canonicalRegistryID == "root")
        #expect(try DirectHermesSessionIdentity.decode(first.record.id, owner: workspace.owner!).anchorID == "root")
        _ = try await client.resolveCanonicalChat(profileID: "alpha")
        #expect(workspace.calls.filter { $0.operation == .sessionResume }.count == 1)
        #expect(workspace.calls.filter { $0.operation == .sessionActivate }.count == 1)
        #expect(!workspace.calls.contains { $0.operation == .sessionCreate })
    }

    @Test func emptyRegistryIsNotCreationAndKnownMissingCanonicalNeverCreatesReplacement() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: Self.profiles()
            case .nativeSessionList: ["sessions": .array([])]
            // Hermes answers a resume by a name nobody holds with 4007.
            case .sessionResume: throw WorkspaceClientError.rejected(code: "4007")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        #expect(try await client.resolveCanonicalChat(profileID: "alpha") == .notCreated(profileID: "alpha"))
        await #expect(throws: DirectHermesSessionError.canonicalMissing(profileID: "alpha", knownID: "known")) {
            try await client.resolveCanonicalChat(profileID: "alpha", previouslyKnownID: "known")
        }
        #expect(!workspace.calls.contains { $0.operation == .sessionCreate })
    }

    /// Hermes' lookup skips a Bot Chat someone archived: it's retired, and the agent gets
    /// a new one, as in Hermes Desktop. Resuming "Bot Chat" by name reopened it.
    @Test func archivedBotChatIsRetiredNotReopenedByName() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .nativeSessionList: return ["sessions": .array([])]
            case .sessionDetail:
                return ["id": payload["session_id"]!, "profile": .string("alpha"),
                        "title": .string("Bot Chat"), "archived": .boolean(true)]
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        #expect(try await client.resolveCanonicalChat(profileID: "alpha") == .notCreated(profileID: "alpha"))
        // One this connection knew, archived since (here or in Hermes Desktop), too.
        #expect(try await client.resolveCanonicalChat(profileID: "alpha", previouslyKnownID: "known")
            == .notCreated(profileID: "alpha"))
        #expect(!workspace.calls.contains { $0.operation == .sessionResume })
    }

    @Test func lazyActivationWithoutProfileEchoRequiresExactKnownNativePair() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles(canonical: "root")
            case .sessionResume: return Self.attached(stored: "root")
            case .sessionActivate:
                return ["session_id": .string("runtime"), "session_key": .string("root"),
                        "running": .boolean(false), "info": .object(["lazy": .boolean(true), "model": .string("launch-fallback")])]
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        _ = try await client.resolveCanonicalChat(profileID: "alpha")
        guard case .resolved(let resolved) = try await client.resolveCanonicalChat(profileID: "alpha") else {
            Issue.record("Expected existing canonical identity")
            return
        }
        #expect(resolved.coordinate.runtimeSessionID == "runtime")
        #expect(resolved.record.sessionRuntime?.model == "model")
        #expect(!workspace.calls.contains { $0.operation == .sessionDetail || $0.operation == .sessionCreate })
    }

    @Test func coldProfileScopedResumeReceiptDoesNotLaunderRESTIntoRuntimeOwnership() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles(canonical: "root")
            case .sessionResume:
                return ["session_id": .string("runtime"), "session_key": .string("tip"),
                        "info": .object(["lazy": .boolean(true)])]
            case .sessionDetail:
                #expect(payload == ["profile": .string("alpha"), "session_id": .string("tip")])
                return ["id": .string("tip"), "profile": .string("foreign")]
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let result = try await Self.client(workspace).resolveCanonicalChat(profileID: "alpha")
        guard case .resolved(let resolved) = result else { Issue.record("Expected scoped resume receipt"); return }
        #expect(resolved.coordinate.profileID == "alpha")
        #expect(resolved.coordinate.runtimeSessionID == "runtime")
        #expect(!workspace.calls.contains { $0.operation == .sessionDetail })
        #expect(!workspace.calls.contains { $0.operation == .sessionCreate })
    }

    @Test func ordinaryDraftUsesExplicitCWDOnlyAndDoesNotBecomeCanonical() async throws {
        let workspace = try SessionWorkspaceStub()
        var state: DirectHermesSessionCreationState?
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionCreate:
                #expect(payload.filter { $0.key != "idempotency_key" } == ["profile": .string("alpha"), "source": .string("bighelp")])
                #expect(payload["idempotency_key"]?.string?.isEmpty == false)
                return Self.created(stored: "ordinary")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, sink: { state = $0 })
        let created = try await client.createOrdinarySession(profileID: "alpha")
        #expect(created.durability == .draft)
        #expect(created.canonicalRegistryID == nil)
        #expect(!created.record.hasAcceptedMessage)
        #expect(state?.requestedCWD == nil)
        #expect(!workspace.calls.contains { $0.operation == .sessionTitle || $0.operation == .promptSubmit })
    }

    @Test func codingCreateUsesThePersistedLaunchIntentAsItsIdempotencyKey() async throws {
        let workspace = try SessionWorkspaceStub()
        let creationID = UUID()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionCreate:
                #expect(payload["idempotency_key"] == .string(creationID.uuidString.lowercased()))
                #expect(payload["cwd"] == .string("/approved/worktree"))
                #expect(payload["cwd_explicit"] == .boolean(true))
                #expect(payload["title"] == .string("Fix the widget"))
                return Self.created(stored: "coding", cwd: "/approved/worktree")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, sink: { _ in })

        let created = try await client.createSession(
            agentID: "alpha", folder: "/approved/worktree", title: "Fix the widget",
            runtime: SessionStartRuntime(), creationID: creationID
        )

        #expect(created.remoteStoredID == "coding")
    }

    @Test(arguments: [false, true])
    func v1CreateFallbackSendsCanonicalRequestAndBindsCanonicalIdentity(echoesSource: Bool) async throws {
        let workspace = try SessionWorkspaceStub()
        let creationID = UUID()
        var createAttempts = 0
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionCreate:
                createAttempts += 1
                if createAttempts < 3 {
                    // The stock v1 gateway rejects both the private source and
                    // the legacy option names before it creates anything. The
                    // first retry also exercises the older cwd_explicit probe.
                    #expect(payload["source"] == .string("bighelp"))
                    #expect(payload["idempotency_key"] == .string(creationID.uuidString.lowercased()))
                    #expect(payload["request_id"] == nil)
                    throw WorkspaceClientError.rejected(code: "invalid_params")
                }
                #expect(payload["source"] == .string("gui"))
                #expect(payload["request_id"] == .string(creationID.uuidString.lowercased()))
                #expect(payload["idempotency_key"] == nil)
                #expect(payload["reasoning"] == .string("high"))
                #expect(payload["reasoning_effort"] == nil)
                #expect(payload["service_tier"] == .string("normal"))
                #expect(payload["fast"] == nil)
                #expect(payload["model"] == .string("selected-model"))
                #expect(payload["provider"] == .string("selected-provider"))
                // The legacy probe strips this key before its retry, but the
                // canonical request must restore the deliberate project pick.
                #expect(payload["cwd"] == .string("/approved/worktree"))
                #expect(payload["cwd_explicit"] == .boolean(true))
                var response = Self.created(stored: "canonical-stored", cwd: "/approved/worktree")
                var info: [String: BighelpJSONValue] = [
                    "profile_name": .string("alpha"), "model": .string("selected-model"),
                    "cwd": .string("/approved/worktree"), "service_tier": .string("normal"),
                    "reasoning_effort": .string("high"), "lazy": .boolean(true),
                ]
                if echoesSource { info["source"] = .string("gui") }
                response["info"] = .object(info)
                return response
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, sink: { _ in })
        let created = try await client.createSession(
            agentID: "alpha", folder: "/approved/worktree", title: "Canonical create",
            runtime: .init(provider: "selected-provider", model: "selected-model",
                           reasoningEffort: "high", fast: false), creationID: creationID
        )

        #expect(createAttempts == 3)
        #expect(created.remoteStoredID == "canonical-stored")
        #expect(created.remoteSource == "gui")
        #expect(created.sessionRuntime == nil, "A lazy session has no running agent to report yet")
        #expect(client.folder(for: created.id) == "/approved/worktree")
    }

    @Test func firstBirthPersistsBeforeCreateAndTitleThenRequiresRegistryReadback() async throws {
        let workspace = try SessionWorkspaceStub()
        var states: [DirectHermesSessionCreationState] = []
        var titled = false
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .nativeSessionList:
                #expect(payload["title"] == .string("Bot Chat"))
                return ["sessions": .array(titled ? [Self.registry("created")] : [])]
            case .sessionCreate:
                #expect(states.last?.phase == .createRequested)
                #expect(payload["idempotency_key"] == .string(states.last?.intentID.lowercased() ?? "missing"))
                #expect(payload.filter { $0.key != "idempotency_key" } == ["profile": .string("alpha"), "title": .string("Bot Chat"),
                                    "hidden": .boolean(true), "follow_profile_config": .boolean(true),
                                    "cwd": .string("/approved/work"), "cwd_explicit": .boolean(true),
                                    "source": .string("bighelp")])
                return Self.created(stored: "created", cwd: "/approved/work")
            case .sessionTitle:
                #expect(states.last?.phase == .titleRequested)
                #expect(payload == ["session_id": .string("runtime"), "title": .string("Bot Chat")])
                titled = true
                return ["pending": .boolean(false), "title": .string("Bot Chat")]
            case .sessionResume: return Self.attached(stored: "created")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, folder: { _ in "/approved/work" }, sink: { states.append($0) })
        let resolved = try await client.createFirstCanonicalChat(profileID: "alpha")
        #expect(resolved.coordinate.storedSessionID == "created")
        #expect(resolved.canonicalRegistryID == "created")
        #expect(resolved.durability == .persisted)
        // Saved before the plugin's try (this host's plugin can't make it), then again before the socket's.
        #expect(states.map(\.phase) == [.createRequested, .createRequested, .created, .titleRequested, .awaitingRegistry,
                                        .canonicalResolved])
        #expect(!workspace.calls.contains { $0.operation == .promptSubmit })
    }

    /// A Bot Chat the app made over its socket was one Hermes moved aside, renamed `Bot Chat (bighelp <id>)`,
    /// the first time another agent messaged the agent. With the plugin's route, Hermes makes it as its own.
    @Test func hermesMakesTheBotChatWhenThePluginCan() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.pluginOperations = [.botChatCreate]
        var states: [DirectHermesSessionCreationState] = []
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .nativeSessionList: return ["sessions": .array([])]
            case .botChatCreate:
                #expect(states.last?.phase == .createRequested)
                #expect(payload == ["profile": .string("alpha"),
                                    "idempotencyKey": .string(states.last?.intentID.lowercased() ?? "missing")])
                return ["ok": .boolean(true), "storedSessionId": .string("local-native"), "created": .boolean(true),
                        "native": .boolean(true)]
            case .sessionResume:
                #expect(payload["session_id"] == .string("local-native"))
                return Self.attached(stored: "local-native")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, folder: { _ in "/approved/work" }, sink: { states.append($0) })
        let resolved = try await client.createFirstCanonicalChat(profileID: "alpha")
        #expect(resolved.coordinate.storedSessionID == "local-native")
        #expect(resolved.canonicalRegistryID == "local-native")
        #expect(states.map(\.phase) == [.createRequested, .canonicalResolved])
        #expect(!workspace.calls.contains { [.sessionCreate, .sessionTitle].contains($0.operation) },
                "The app made the Bot Chat over its socket")
    }

    /// Every connection reloads the saved creation records, and one it refuses stops every chat on that
    /// computer: the Bot Chat Hermes made, and a new chat, both "an unsupported or invalid response".
    @Test func aHermesMadeBotChatsRecordLoadsOnTheNextConnection() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.pluginOperations = [.botChatCreate]
        var saved: DirectHermesSessionCreationState?
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .nativeSessionList: return ["sessions": .array([])]
            case .botChatCreate: return ["ok": .boolean(true), "storedSessionId": .string("local-native")]
            case .sessionResume: return Self.attached(stored: "local-native")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        _ = try await Self.client(workspace, sink: { saved = $0 }).createFirstCanonicalChat(profileID: "alpha")
        let record = try JSONDecoder().decode(DirectHermesSessionCreationState.self,
                                              from: JSONEncoder().encode(try #require(saved)))
        #expect(record.phase == .canonicalResolved && record.canonicalRegistryID == "local-native")
        let authority = try #require(workspace.owner?.authority)
        workspace.owner = WorkspaceOwner(authority: authority, authenticationGeneration: UUID(), connectionGeneration: UUID())
        try Self.client(workspace, sink: { _ in }).restoreCreationState(record)
    }

    /// 2.6.30 saved that record with the Bot Chat's stored ID and no runtime ID. Phones that have one load it.
    @Test func aBotChatRecordFrom2_6_30Loads() async throws {
        let workspace = try SessionWorkspaceStub()
        let owner = try #require(workspace.owner)
        let saved = DirectHermesSessionCreationState(
            schemaVersion: 1, intentID: UUID().uuidString, scopeID: owner.cacheScopeID, profileID: "alpha",
            purpose: .firstCanonical, connectionGeneration: UUID(), phase: .canonicalResolved,
            storedSessionID: "local-native", runtimeSessionID: nil, canonicalRegistryID: "local-native")
        let client = Self.client(workspace, sink: { _ in })
        try client.restoreCreationState(saved)
        #expect(try client.pendingCreation(profileID: "alpha")?.storedSessionID == nil)

        var other = saved
        other.storedSessionID = "another-chat"
        #expect(throws: WorkspaceClientError.invalidResponse, "Only that record is repaired") {
            try other.validated(for: owner)
        }
    }

    /// The agent's gateway couldn't start and Hermes made nothing: the socket makes the Bot Chat, so the
    /// person can still chat.
    @Test func aBotChatStillOpensWhenTheAgentsGatewayCantStart() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.pluginOperations = [.botChatCreate]
        var titled = false
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .nativeSessionList: return ["sessions": .array(titled ? [Self.registry("created")] : [])]
            case .botChatCreate: throw WorkspaceClientError.rejected(code: "bot_chat_gateway_unavailable")
            case .sessionCreate: return Self.created(stored: "created", cwd: "/approved/work")
            case .sessionTitle:
                titled = true
                return ["pending": .boolean(false), "title": .string("Bot Chat")]
            case .sessionResume: return Self.attached(stored: "created")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, folder: { _ in "/approved/work" }, sink: { _ in })
        let resolved = try await client.createFirstCanonicalChat(profileID: "alpha")
        #expect(resolved.coordinate.storedSessionID == "created")
        #expect(workspace.calls.filter { $0.operation == .sessionCreate }.count == 1)
    }

    /// A lost reply: the next try asks again under the same key, so Hermes hands back the same chat.
    @Test func aRetriedHermesBotChatUsesTheSameKey() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.pluginOperations = [.botChatCreate]
        var keys: [BighelpJSONValue?] = []
        var fails = true
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .nativeSessionList: return ["sessions": .array([])]
            case .botChatCreate:
                keys.append(payload["idempotencyKey"])
                if fails { fails = false; throw WorkspaceClientError.transportUnavailable }
                return ["ok": .boolean(true), "storedSessionId": .string("local-native")]
            case .sessionResume: return Self.attached(stored: "local-native")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, folder: { _ in "/approved/work" }, sink: { _ in })
        await #expect(throws: (any Error).self) { try await client.createFirstCanonicalChat(profileID: "alpha") }
        let resolved = try await client.createFirstCanonicalChat(profileID: "alpha")
        #expect(resolved.coordinate.storedSessionID == "local-native")
        #expect(keys.count == 2 && keys[0] == keys[1])
    }

    @Test func missingDurableSinkPreventsCreateAndFailedSinkDoesNotDispatch() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: Self.profiles()
            case .nativeSessionList: ["sessions": .array([])]
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        await #expect(throws: DirectHermesSessionError.creationPersistenceRequired) {
            try await Self.client(workspace).createFirstCanonicalChat(profileID: "alpha")
        }
        await #expect(throws: SessionFixtureError.disk) {
            try await Self.client(workspace, sink: { _ in throw SessionFixtureError.disk })
                .createFirstCanonicalChat(profileID: "alpha")
        }
        #expect(!workspace.calls.contains { $0.operation == .sessionCreate || $0.operation == .sessionTitle })
    }

    /// #440: the reply to the agent's first Bot Chat create was lost (the socket dropped). Its title was
    /// never asked for, so it can't hold the agent's Bot Chat: after a restore the app creates again
    /// under the same idempotency key (Hermes hands back the same session while it still has it) and
    /// finishes, instead of refusing every later attempt.
    @Test func aLostFirstCreateRetriesUnderTheSameKeyAfterRestore() async throws {
        let workspace = try SessionWorkspaceStub()
        var retained: DirectHermesSessionCreationState?
        var failCreate = true
        var titled = false
        var keys: [String] = []
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .nativeSessionList: return ["sessions": .array(titled ? [Self.registry("retried")] : [])]
            case .sessionCreate:
                keys.append(payload["idempotency_key"]?.string ?? "")
                if failCreate { throw WorkspaceClientError.outcomeUnknown }
                return Self.created(stored: "retried")
            case .sessionTitle:
                titled = true
                return ["pending": .boolean(false), "title": .string("Bot Chat")]
            case .sessionResume: return Self.attached(stored: "retried")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let first = Self.client(workspace, sink: { retained = $0 })
        await #expect(throws: WorkspaceClientError.outcomeUnknown) {
            try await first.createFirstCanonicalChat(profileID: "alpha")
        }
        let saved = try #require(retained)
        #expect(saved.purpose == .firstCanonical && saved.phase == .createRequested)
        let restored = try JSONDecoder().decode(DirectHermesSessionCreationState.self, from: JSONEncoder().encode(saved))
        let authority = try #require(workspace.owner?.authority)
        workspace.owner = WorkspaceOwner(authority: authority, authenticationGeneration: UUID(), connectionGeneration: UUID())
        let second = Self.client(workspace, sink: { retained = $0 })
        try second.restoreCreationState(restored)
        failCreate = false
        let resolved = try await second.createFirstCanonicalChat(profileID: "alpha")
        #expect(resolved.coordinate.storedSessionID == "retried")
        #expect(retained?.phase == .canonicalResolved)
        #expect(keys.count == 2)
        #expect(keys.allSatisfy { $0 == saved.intentID.lowercased() }, "One logical create, one key")
    }

    /// #440: an unfinished first Bot Chat never blocks New Chat for that agent.
    @Test func anUnfinishedFirstBotChatDoesNotBlockNewChatsAfterRestore() async throws {
        let workspace = try SessionWorkspaceStub()
        var retained: DirectHermesSessionCreationState?
        var failCreate = true
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .nativeSessionList: return ["sessions": .array([])]
            case .sessionCreate:
                if failCreate { throw WorkspaceClientError.outcomeUnknown }
                return Self.created(stored: "ordinary")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let first = Self.client(workspace, sink: { retained = $0 })
        await #expect(throws: WorkspaceClientError.outcomeUnknown) {
            try await first.createFirstCanonicalChat(profileID: "alpha")
        }
        let saved = try #require(retained)
        let restored = try JSONDecoder().decode(DirectHermesSessionCreationState.self, from: JSONEncoder().encode(saved))
        let authority = try #require(workspace.owner?.authority)
        workspace.owner = WorkspaceOwner(authority: authority, authenticationGeneration: UUID(), connectionGeneration: UUID())
        let second = Self.client(workspace, sink: { retained = $0 })
        try second.restoreCreationState(restored)
        failCreate = false
        let session = try await second.createOrdinarySession(profileID: "alpha")
        #expect(session.record.agentIDs == ["alpha"])
        #expect(retained?.purpose == .ordinary && retained?.phase == .complete)
    }

    @Test func unconfirmedOrdinaryNewChatDoesNotBlockTheNextOneEvenAfterRestore() async throws {
        let workspace = try SessionWorkspaceStub()
        var retained: DirectHermesSessionCreationState?
        var failCreate = true
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .nativeSessionList: return ["sessions": .array([])]
            case .sessionCreate:
                if failCreate { throw WorkspaceClientError.outcomeUnknown }
                return Self.created(stored: "second")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let first = Self.client(workspace, sink: { retained = $0 })
        await #expect(throws: WorkspaceClientError.outcomeUnknown) {
            try await first.createOrdinarySession(profileID: "alpha")
        }
        let saved = try #require(retained)
        #expect(saved.purpose == .ordinary && saved.phase == .createRequested)

        // The saved unfinished attempt is restored on the next launch, and a new
        // chat for the same agent still starts.
        let restored = try JSONDecoder().decode(DirectHermesSessionCreationState.self, from: JSONEncoder().encode(saved))
        let authority = try #require(workspace.owner?.authority)
        workspace.owner = WorkspaceOwner(authority: authority, authenticationGeneration: UUID(), connectionGeneration: UUID())
        let second = Self.client(workspace, sink: { retained = $0 })
        try second.restoreCreationState(restored)
        failCreate = false
        let session = try await second.createOrdinarySession(profileID: "alpha")
        #expect(session.record.agentIDs == ["alpha"])
        #expect(retained?.phase == .complete)
        #expect(workspace.calls.filter { $0.operation == .sessionCreate }.count == 2)
    }

    @Test func titleConflictAdoptsOnlyExactRegistryWinnerWithoutIntroOrSecondCreate() async throws {
        let workspace = try SessionWorkspaceStub()
        var conflict = false
        var state: DirectHermesSessionCreationState?
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .nativeSessionList: return ["sessions": .array(conflict ? [Self.registry("winner")] : [])]
            case .sessionCreate: return Self.created(stored: "losing-draft")
            case .sessionTitle:
                conflict = true
                throw WorkspaceClientError.rejected(code: "4022")
            case .sessionResume: return Self.attached(stored: "winner")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, sink: { state = $0 })
        let resolved = try await client.createFirstCanonicalChat(profileID: "alpha")
        #expect(resolved.canonicalRegistryID == "winner")
        #expect(resolved.coordinate.storedSessionID == "winner")
        #expect(state?.storedSessionID == "losing-draft")
        #expect(state?.canonicalRegistryID == "winner")
        #expect(workspace.calls.filter { $0.operation == .sessionCreate }.count == 1)
        #expect(!workspace.calls.contains { $0.operation == .promptSubmit || $0.operation == .sessionDelete })
    }

    @Test func lateOwnerChangeRejectsCatalogWithoutPublishingForeignBinding() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, _ in
            if operation == .profilesList { return Self.profiles() }
            workspace.owner = nil
            return ["sessions": .array([Self.session(id: "stored")]), "total": .integer(1),
                    "limit": .integer(100), "offset": .integer(0)]
        }
        let client = Self.client(workspace)
        await #expect(throws: WorkspaceClientError.ownerChanged) { try await client.list() }
    }

    @Test func resolvingExistingSessionPreservesLocalDraftAndNeverSendsAppID() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionsList:
                return ["sessions": .array([Self.session(id: "stored")]), "total": .integer(1),
                        "limit": .integer(100), "offset": .integer(0)]
            case .sessionResume:
                #expect(payload["session_id"] == .string("stored"))
                return Self.attached(stored: "stored")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        var record = try #require(try await client.list().first)
        record.draft = "Keep this unsent text"
        record.remoteSource = "direct-hermes"
        let resolved = try await client.resolveSession(record)
        #expect(resolved.record.draft == "Keep this unsent text")
        #expect(resolved.record.remoteSource == "tui")
        #expect(resolved.coordinate.sessionID == record.id)
    }

    @Test func flagsAndDeleteUseNativeStoredIDAndExactAcknowledgements() async throws {
        let workspace = try SessionWorkspaceStub()
        var pinned = false
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionsList:
                return ["sessions": .array([Self.session(id: "stored")]), "total": .integer(1),
                        "limit": .integer(100), "offset": .integer(0)]
            case .sessionUpdate:
                #expect(payload["session_id"] == .string("stored"))
                #expect(payload["profile"] == .string("alpha"))
                pinned = true
                return ["ok": .boolean(true), "title": .string("Session"), "pinned": .boolean(true)]
            case .sessionDetail:
                var detail = try #require(Self.session(id: "stored").object)
                detail["pinned"] = .integer(pinned ? 1 : 0)
                return detail
            case .sessionDelete:
                #expect(payload == ["session_id": .string("stored"), "profile": .string("alpha")])
                return ["ok": .boolean(true), "already_absent": .boolean(true)]
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        let record = try #require(try await client.list().first)
        try await client.setPinned(record, pinned: true)
        await #expect(throws: DirectHermesSessionError.nativeRowDeletionOnly) {
            try await client.delete(record)
        }
        let deleted = try await client.deleteNativeRow(record)
        #expect(deleted.rowID == "stored")
        #expect(deleted.mayRetainOtherHistory)
        #expect(throws: WorkspaceClientError.invalidRequest) { try client.coordinate(for: record.id) }
    }

    /// Hermes keeps a chat you had open running for a while after you archive
    /// it. Refreshing used to bring the chat back until Hermes closed it.
    @Test(arguments: ["idle", "working"])
    func anArchivedChatStaysGoneWhileHermesStillHasItOpen(status: String) async throws {
        let workspace = try SessionWorkspaceStub()
        var archived = false
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionsList: return Self.ownershipPage(archived ? [] : [Self.session(id: "stored")])
            case .sessionResume: return Self.attached(stored: "stored")
            case .sessionUpdate:
                archived = true
                return ["ok": .boolean(true), "archived": .boolean(true)]
            case .sessionDetail:
                var detail = try #require(Self.session(id: "stored").object)
                detail["archived"] = .integer(archived ? 1 : 0)
                return detail
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, sink: { _ in })
        let record = try #require(try await client.list().first)
        #expect(try await client.resolveSession(record).coordinate.runtimeSessionID == "runtime")
        var open = try #require(Self.activeSession(stored: "stored", status: status).object)
        open["id"] = .string("runtime")
        workspace.activeSessions = [.object(open)]

        try await client.archive(record)
        #expect(try await client.list().isEmpty)
        #expect(try await client.list().isEmpty, "Still gone on the next refresh")

        // Unarchived somewhere else: Hermes lists it again, so it's back.
        archived = false
        #expect(try await client.list().map(\.id) == [record.id])
    }

    /// #440: the title's reply was lost. The next attempt finds no Bot Chat in the registry, resumes the
    /// session Hermes made (no second create) and asks for the same title again, which can't change
    /// anything else, instead of refusing every later attempt.
    @Test func anUnknownTitleResultResumesItsSessionAndFinishesOnRetry() async throws {
        let workspace = try SessionWorkspaceStub()
        var retained: DirectHermesSessionCreationState?
        var titleReplies = 0
        var titled = false
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles()
            case .nativeSessionList: return ["sessions": .array(titled ? [Self.registry("created")] : [])]
            case .sessionCreate: return Self.created(stored: "created")
            case .sessionTitle:
                titleReplies += 1
                if titleReplies == 1 { throw WorkspaceClientError.outcomeUnknown }
                titled = true
                return ["pending": .boolean(false), "title": .string("Bot Chat")]
            case .sessionResume: return Self.attached(stored: "created")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace, sink: { retained = $0 })
        await #expect(throws: WorkspaceClientError.outcomeUnknown) {
            try await client.createFirstCanonicalChat(profileID: "alpha")
        }
        #expect(retained?.phase == .titleRequested)
        #expect(retained?.storedSessionID == "created")
        let resolved = try await client.createFirstCanonicalChat(profileID: "alpha")
        #expect(resolved.coordinate.storedSessionID == "created")
        #expect(retained?.phase == .canonicalResolved)
        #expect(workspace.calls.filter { $0.operation == .sessionCreate }.count == 1, "No second chat")
        #expect(workspace.calls.filter { $0.operation == .sessionTitle }.count == 2)
    }

    @Test func metadataTargetsStaySeparateFromNonCompressionTranscriptContinuation() async throws {
        @MainActor final class FixtureState {
            var latestCatalogID = "catalog-tip-1"
            var pinned = false
        }
        let workspace = try SessionWorkspaceStub()
        let state = FixtureState()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionsList:
                var row = try #require(Self.session(id: state.latestCatalogID).object)
                row["_lineage_root_id"] = .string("root")
                row["_lineage_ids"] = .array(state.latestCatalogID == "catalog-tip-1"
                    ? [.string("root"), .string("catalog-tip-1")]
                    : [.string("root"), .string("catalog-tip-1"), .string("catalog-tip-2")])
                return ["sessions": .array([.object(row)]), "total": .integer(1),
                        "limit": .integer(100), "offset": .integer(0)]
            case .sessionHistory:
                return ["session_id": .string("unrelated-continuation"), "profile": .string("alpha"),
                        "messages": .array([]),
                        "pagination": .object(["offset": payload["offset"]!, "limit": payload["limit"]!,
                                               "order": payload["order"]!, "returned": .integer(0)])]
            case .sessionResume:
                // A saved chat is opened before its title is set; the newest row of the chat opens.
                return Self.attached(stored: "catalog-tip-2")
            case .sessionTitle:
                return ["pending": .boolean(false), "title": payload["title"]!]
            case .sessionUpdate:
                #expect(payload["session_id"] == .string("root"))
                state.pinned = true
                return ["ok": .boolean(true), "title": .string("Root"), "pinned": .boolean(true)]
            case .sessionDetail:
                return ["id": payload["session_id"]!, "profile": .string("alpha"),
                        "title": .string("Renamed"), "pinned": .boolean(state.pinned)]
            case .sessionDelete:
                #expect(payload["session_id"] == .string("catalog-tip-2"))
                return ["ok": .boolean(true)]
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        let first = try #require(try await client.list().first)
        state.latestCatalogID = "catalog-tip-2"
        let second = try #require(try await client.list().first)
        #expect(first.id == second.id)
        #expect(first.remoteStoredID == "catalog-tip-1")
        #expect(second.remoteStoredID == "catalog-tip-2")
        let hydrated = try await client.hydrate(second)
        #expect(hydrated.remoteStoredID == "unrelated-continuation")
        try await client.rename(hydrated, title: "Renamed")
        try await client.setPinned(hydrated, pinned: true)
        await #expect(throws: DirectHermesSessionError.nativeRowDeletionOnly) { try await client.delete(hydrated) }
        let deleted = try await client.deleteNativeRow(hydrated)
        #expect(deleted.rowID == "catalog-tip-2")
        #expect(deleted.mayRetainOtherHistory)
    }

    /// Hermes hides every Bot Chat, so its session list never has one. The agent list names it
    /// (`canonical_session`): each refresh keeps it, rather than dropping the agent's chat from the app.
    @Test func everyRefreshKeepsTheAgentsHiddenBotChat() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList:
                // Like Hermes: the agent list names each Bot Chat only with the agents' sessions
                // (`include_sessions`, on unless it's turned off).
                return payload["include_sessions"] == .boolean(false) ? Self.profiles() : Self.profiles(canonical: "bot-chat")
            case .sessionsList: return Self.ownershipPage([Self.session(id: "other")])
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        for _ in 0..<2 {
            let records = try await client.list()
            let botChat = try #require(records.first { $0.remoteStoredID == "bot-chat" })
            #expect(botChat.isBotChat)
            #expect(botChat.agentIDs == ["alpha"])
            #expect(records.contains { $0.remoteStoredID == "other" })
        }
    }

    @Test func reopeningUsesBotChatLastMessageTimeAndExcludesUnchattedBots() async throws {
        let launchTime = Date(timeIntervalSince1970: 1_700_300_000)
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let chattedAt = Date(timeIntervalSince1970: 1_700_010_000)
        let newerOtherChatAt = Date(timeIntervalSince1970: 1_700_020_000)
        let followUpAt = Date(timeIntervalSince1970: 1_700_040_000)

        @MainActor final class State {
            var chattedLastActive: Double = 1_700_010_000
            var chattedPreview = "See you tomorrow"
            var chattedCount = 4
        }
        let state = State()
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList:
                return ["profiles": .array([
                    .object([
                        "name": .string("alpha"), "display_name": .string("Alpha"),
                        "canonical_session": .object([
                            "id": .string("alpha-bot"), "resolved_id": .string("alpha-bot"),
                            "title": .string("Bot Chat"),
                            "preview": .string(state.chattedPreview),
                            "started_at": .number(startedAt.timeIntervalSince1970),
                            "last_active": .number(state.chattedLastActive),
                            "message_count": .integer(state.chattedCount),
                            "live_message_count": .integer(state.chattedCount),
                        ]),
                    ]),
                    .object([
                        "name": .string("beta"), "display_name": .string("Beta"),
                        "canonical_session": .object([
                            "id": .string("beta-bot"), "resolved_id": .string("beta-bot"),
                            "title": .string("Bot Chat"),
                            "preview": .string(""),
                            "started_at": .number(startedAt.timeIntervalSince1970),
                            "last_active": .number(startedAt.timeIntervalSince1970),
                            "message_count": .integer(0),
                            "live_message_count": .integer(0),
                        ]),
                    ]),
                ])]
            case .sessionsList:
                var other = try #require(Self.session(id: "other").object)
                other["started_at"] = .number(startedAt.timeIntervalSince1970)
                other["last_active"] = .number(newerOtherChatAt.timeIntervalSince1970)
                return Self.ownershipPage([.object(other)])
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = DirectHermesSessionCatalogClient(
            workspace: workspace, owner: workspace.owner!,
            currentOwner: { workspace.owner }, now: { launchTime }
        )

        let first = try await client.list()
        let alphaBot = try #require(first.first { $0.remoteStoredID == "alpha-bot" })
        let betaBot = try #require(first.first { $0.remoteStoredID == "beta-bot" })
        #expect(alphaBot.createdAt == startedAt)
        #expect(alphaBot.updatedAt == chattedAt)
        #expect(alphaBot.catalogPreview == "See you tomorrow")
        #expect(alphaBot.hasAcceptedMessage)
        #expect(betaBot.createdAt == startedAt)
        #expect(betaBot.updatedAt == startedAt)
        #expect(!betaBot.hasAcceptedMessage)

        let store = SessionCatalogStore(client: DemoSessionCatalogClient(records: first), defaults: isolatedDefaults())
        try await store.load()
        #expect(store.recentSummaries.map(\.id) == [
            try #require(first.first { $0.remoteStoredID == "other" }).id,
            alphaBot.id,
        ])
        #expect(!store.recentSummaries.contains { $0.id == betaBot.id })

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let inboxRows = store.recentSummaries.map { ChatsInboxRow(session: $0, hostID: nil, isCode: false) }
        let sections = ChatsInboxProjection.sections(inboxRows, now: launchTime, calendar: utc)
        #expect(sections.allSatisfy { $0.kind != .today })

        // A later refresh while the app stays open reflects a real new remote message without bumping idle bots.
        state.chattedLastActive = followUpAt.timeIntervalSince1970
        state.chattedPreview = "New reply"
        state.chattedCount = 6
        let second = try await client.list()
        let updatedAlpha = try #require(second.first { $0.remoteStoredID == "alpha-bot" })
        let updatedBeta = try #require(second.first { $0.remoteStoredID == "beta-bot" })
        #expect(updatedAlpha.updatedAt == followUpAt)
        #expect(updatedAlpha.catalogPreview == "New reply")
        #expect(updatedBeta.updatedAt == startedAt)
        #expect(!updatedBeta.hasAcceptedMessage)
    }

    @Test func openingBotChatWithoutSendingDoesNotBumpItsTimestamp() async throws {
        let launchTime = Date(timeIntervalSince1970: 1_700_300_000)
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let lastRealMessageAt = Date(timeIntervalSince1970: 1_700_010_000)
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList:
                return ["profiles": .array([
                    .object([
                        "name": .string("alpha"), "display_name": .string("Alpha"),
                        "canonical_session": .object([
                            "id": .string("alpha-bot"), "resolved_id": .string("alpha-bot"),
                            "title": .string("Bot Chat"),
                            "preview": .string("Earlier message"),
                            "started_at": .number(startedAt.timeIntervalSince1970),
                            "last_active": .number(lastRealMessageAt.timeIntervalSince1970),
                            "message_count": .integer(2),
                            "live_message_count": .integer(2),
                        ]),
                    ]),
                    .object([
                        "name": .string("beta"), "display_name": .string("Beta"),
                        "canonical_session": .object([
                            "id": .string("beta-bot"), "resolved_id": .string("beta-bot"),
                            "title": .string("Bot Chat"),
                            "preview": .string(""),
                            "started_at": .number(startedAt.timeIntervalSince1970),
                            "last_active": .number(startedAt.timeIntervalSince1970),
                            "message_count": .integer(0),
                            "live_message_count": .integer(0),
                        ]),
                    ]),
                ])]
            case .sessionsList:
                return Self.ownershipPage([])
            case .sessionResume:
                let profile = payload["profile"]?.string ?? "alpha"
                let stored = payload["session_id"]?.string ?? "alpha-bot"
                return Self.attached(stored: stored, profile: profile)
            default:
                throw WorkspaceClientError.invalidRequest
            }
        }
        let client = DirectHermesSessionCatalogClient(
            workspace: workspace, owner: workspace.owner!,
            currentOwner: { workspace.owner }, now: { launchTime }
        )

        guard case .resolved(let openedAlpha) = try await client.resolveCanonicalChat(profileID: "alpha") else {
            Issue.record("Expected alpha canonical chat to resolve")
            return
        }
        #expect(openedAlpha.record.updatedAt == lastRealMessageAt)
        #expect(openedAlpha.record.hasAcceptedMessage)

        guard case .resolved(let openedBeta) = try await client.resolveCanonicalChat(profileID: "beta") else {
            Issue.record("Expected beta canonical chat to resolve")
            return
        }
        #expect(openedBeta.record.updatedAt == startedAt)
        #expect(!openedBeta.record.hasAcceptedMessage)

        let listed = try await client.list()
        #expect(try #require(listed.first { $0.remoteStoredID == "alpha-bot" }).updatedAt == lastRealMessageAt)
        #expect(try #require(listed.first { $0.remoteStoredID == "beta-bot" }).updatedAt == startedAt)
        #expect(!(try #require(listed.first { $0.remoteStoredID == "beta-bot" }).hasAcceptedMessage))
    }

    @Test func legacyBotChatWithoutTimestampsDoesNotStampLaunchTime() async throws {
        let launchTime = Date(timeIntervalSince1970: 1_700_300_000)
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList:
                return ["profiles": .array([.object([
                    "name": .string("alpha"), "display_name": .string("Alpha"),
                    "canonical_session": .object([
                        "id": .string("legacy-bot"), "resolved_id": .string("legacy-bot"),
                        "title": .string("Bot Chat"),
                        "started_at": .number(0),
                        "last_active": .number(0),
                    ]),
                ])])]
            case .sessionsList:
                return Self.ownershipPage([])
            default:
                throw WorkspaceClientError.invalidRequest
            }
        }
        let client = DirectHermesSessionCatalogClient(
            workspace: workspace, owner: workspace.owner!,
            currentOwner: { workspace.owner }, now: { launchTime }
        )
        let botChat = try #require(try await client.list().first { $0.remoteStoredID == "legacy-bot" })
        #expect(botChat.updatedAt == .distantPast)
        #expect(botChat.createdAt == .distantPast)
        #expect(!botChat.hasAcceptedMessage)
    }

    /// Hermes' idle sweep (`sessions.auto_archive`) archives chats nobody touched for days; they stay in the
    /// lists. A chat someone archived waits in Archived Chats, which restores it.
    @Test func idleSweptChatsStayListedAndArchivedOnesWaitInArchivedChats() async throws {
        @MainActor final class Updates { var payloads: [[String: BighelpJSONValue]] = [] }
        let updates = Updates()
        var swept = try #require(Self.session(id: "swept").object)
        swept["archived"] = .boolean(true)
        swept["auto_archived"] = .integer(1)
        var archived = try #require(Self.session(id: "taco-order").object)
        archived["archived"] = .boolean(true)
        archived["auto_archived"] = .integer(0)
        archived["source"] = .string("imsg")
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionsList:
                if payload["archived"] == .string("only") {
                    return Self.ownershipPage([.object(archived), .object(swept)])
                }
                #expect(payload["archived"] == .string("include"))
                return Self.ownershipPage([Self.session(id: "plain"), .object(swept), .object(archived)])
            case .sessionUpdate:
                updates.payloads.append(payload)
                return ["ok": .boolean(true)]
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        #expect(try await client.list().compactMap(\.remoteStoredID).sorted() == ["plain", "swept"])
        let chats = try await client.archivedChats()
        #expect(chats.map(\.storedID) == ["taco-order"])
        #expect(SessionOrigin.label(chats.first?.source) == "iMessage")
        try await client.restoreArchivedChat(try #require(chats.first))
        #expect(updates.payloads.first?["archived"] == .boolean(false))
        #expect(updates.payloads.first?["session_id"] == .string("taco-order"))
    }

    /// Delete's only home is Archived Chats: a chat in the lists may still be live on Hermes, which
    /// refuses to remove it, so the lists offer no Delete at all. An archived row is deleted by its
    /// stored id (`session.delete`), and the row it was showing goes with it.
    @Test func deletingAnArchivedChatRemovesTheStoredRowItShowed() async throws {
        @MainActor final class Deletions { var targets: [(String, String)] = [] }
        let deletions = Deletions()
        var archived = try #require(Self.session(id: "taco-order").object)
        archived["archived"] = .boolean(true)
        archived["auto_archived"] = .integer(0)
        let workspace = try SessionWorkspaceStub()
        workspace.hasSocketEdits = true
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionsList:
                #expect(payload["archived"] == .string("only"))
                return Self.ownershipPage([.object(archived)])
            case .nativeSessionDelete:
                let target = try #require(payload["session_id"]?.string)
                deletions.targets.append((target, try #require(payload["profile"]?.string)))
                return ["deleted": .string(target)]
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        #expect(client.canDeleteArchivedChats)
        let chat = try #require(try await client.archivedChats().first)
        try await client.deleteArchivedChat(chat)
        #expect(deletions.targets.count == 1)
        #expect(deletions.targets.first?.0 == "taco-order")
        #expect(deletions.targets.first?.1 == "alpha")
    }

    /// A chat archived on another device can still be known here. Once deleted, nothing on this
    /// phone may point at it, or a later tap tries to open a chat that's gone.
    @Test func deletingAnArchivedChatForgetsItsLocalCopy() async throws {
        let row = Self.session(id: "taco-order")
        let workspace = try SessionWorkspaceStub()
        workspace.hasSocketEdits = true
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionsList: return Self.ownershipPage([row])
            case .nativeSessionDelete: return ["deleted": try #require(payload["session_id"])]
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        let record = try #require(try await client.list().first)
        _ = try client.coordinate(for: record.id)

        try await client.deleteArchivedChat(SessionArchivedChat(profileID: "alpha", storedID: "taco-order", title: "Chat",
                                                                source: nil, preview: nil, lastActive: nil))
        #expect(throws: WorkspaceClientError.invalidRequest) { _ = try client.coordinate(for: record.id) }
    }

    @Test(arguments: [("telegram", "Still open in Telegram. Close it there, then try again."),
                      ("bighelp", "Still open. Try again in a moment.")])
    func aChatStillOpenSaysWhatToDo(source: String, expected: String) {
        let refusal = WorkspaceClientError.rejected(code: "4023", message: HermesRefusalMessage("cannot delete an active session"))
        #expect(ArchivedChatDeleteRefusal.message(for: refusal, source: source) == expected)
    }

    @Test func anyOtherRefusalKeepsHermesWords() {
        let refusal = DirectHermesError.rpcRejected(code: 5036, message: HermesRefusalMessage("delete failed: disk full"))
        #expect(ArchivedChatDeleteRefusal.message(for: refusal, source: "telegram")
                    == "Couldn't delete this chat. Hermes said: delete failed: disk full")
        #expect(ArchivedChatDeleteRefusal.message(for: CancellationError(), source: nil) == "Couldn't delete this chat. Try again.")
    }

    @Test func canonicalPinUsesRegistryIdentity() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles(canonical: "canonical-root", resolved: "tip")
            case .sessionResume: return Self.attached(stored: "tip")
            case .sessionUpdate:
                #expect(payload["session_id"] == .string("canonical-root"))
                return ["ok": .boolean(true), "title": .string("Bot Chat"), "pinned": .boolean(true)]
            case .sessionDetail:
                return ["id": .string("canonical-root"), "profile": .string("alpha"), "pinned": .boolean(true)]
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let client = Self.client(workspace)
        guard case .resolved(let resolved) = try await client.resolveCanonicalChat(profileID: "alpha") else {
            Issue.record("Expected canonical")
            return
        }
        try await client.setPinned(resolved.record, pinned: true)
    }

    /// Hermes won't rename a hidden "Bot Chat": hidden is what makes it the agent's Bot
    /// Chat. Shown first, it's a regular chat to rename. Archived, it's hidden too, which
    /// retires it as Hermes Desktop does. Either way the agent's next Bot Chat is new.
    @Test func renamingOrArchivingABotChatRetiresIt() async throws {
        @MainActor final class Updates { var payloads: [[String: BighelpJSONValue]] = [] }
        let updates = Updates()
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles(canonical: "canonical-root", resolved: "tip")
            case .sessionResume, .sessionActivate: return Self.attached(stored: "tip")
            case .sessionTitle: return ["pending": .boolean(false), "title": payload["title"]!]
            case .sessionUpdate:
                updates.payloads.append(payload)
                return payload.merging(["ok": .boolean(true)]) { $1 }
            case .sessionDetail:
                return ["id": payload["session_id"]!, "profile": .string("alpha"), "title": .string("Trip"),
                        "archived": .boolean(true), "hidden": .boolean(true)]
            default:
                Issue.record("Unexpected \(operation)")
                throw WorkspaceClientError.invalidRequest
            }
        }
        let renaming = Self.client(workspace)
        guard case .resolved(let botChat) = try await renaming.resolveCanonicalChat(profileID: "alpha") else {
            Issue.record("Expected the Bot Chat")
            return
        }
        try await renaming.rename(botChat.record, title: "Trip")
        #expect(updates.payloads.first == ["session_id": .string("canonical-root"), "profile": .string("alpha"),
                                           "hidden": .boolean(false)])
        #expect(workspace.calls.contains { $0.operation == .sessionTitle && $0.payload["title"] == .string("Trip") })

        let archiving = Self.client(workspace)
        guard case .resolved(let another) = try await archiving.resolveCanonicalChat(profileID: "alpha") else {
            Issue.record("Expected the Bot Chat")
            return
        }
        updates.payloads = []
        try await archiving.archive(another.record)
        #expect(updates.payloads == [["session_id": .string("canonical-root"), "profile": .string("alpha"),
                                      "archived": .boolean(true)],
                                     ["session_id": .string("canonical-root"), "profile": .string("alpha"),
                                      "hidden": .boolean(true)]])
    }

    /// New Bot Chat sets the Bot Chat aside: Hermes won't rename a hidden "Bot Chat", so the row it
    /// renames is unhidden first, even when that isn't the registry's root (a chat Hermes compacted
    /// before it compacted in place) or the app no longer knows the root after a reconnect.
    @Test func newBotChatUnhidesTheRowItRenames() async throws {
        @MainActor final class Host { var hidden: Set<String> = ["canonical-root", "tip"]; var title = "Bot Chat" }
        let host = Host()
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles(canonical: "canonical-root", resolved: "tip")
            case .sessionResume, .sessionActivate: return Self.attached(stored: "tip")
            case .sessionUpdate:
                if payload["hidden"] == .boolean(false), let id = payload["session_id"]?.string { host.hidden.remove(id) }
                return payload.merging(["ok": .boolean(true)]) { $1 }
            case .sessionTitle:
                // As Hermes' SessionDB.set_session_title answers for the live row.
                guard !host.hidden.contains("tip") else {
                    throw WorkspaceClientError.rejected(code: "4022", message: HermesRefusalMessage(
                        "This is the bot's canonical Bot Chat — its name is its identity, and renaming it would orphan the conversation."))
                }
                host.title = payload["title"]?.string ?? host.title
                return ["pending": .boolean(false), "title": .string(host.title)]
            case .sessionDetail:
                return ["id": payload["session_id"]!, "profile": .string("alpha"), "title": .string(host.title),
                        "hidden": .boolean(host.hidden.contains(payload["session_id"]?.string ?? ""))]
            default:
                Issue.record("Unexpected \(operation)")
                throw WorkspaceClientError.invalidRequest
            }
        }
        let sessions = Self.client(workspace)
        guard case .resolved(let botChat) = try await sessions.resolveCanonicalChat(profileID: "alpha") else {
            Issue.record("Expected the Bot Chat")
            return
        }
        let retired = SessionRecord.retiredBotChatTitle(at: .now)
        try await sessions.rename(botChat.record, title: retired)
        #expect(host.title == (try SessionTitleRules.validated(retired)))
        #expect(host.hidden.isEmpty, "The retired Bot Chat shows as a regular chat")
    }

    /// After a reconnect the idle Bot Chat wasn't in Hermes' saved list (it's hidden) nor among its
    /// busy live chats, so the app rebuilt it as unsaved and New Bot Chat refused it ("Check the
    /// connection") without asking Hermes, which has its row.
    @Test func newBotChatWorksOnABotChatTheAppNoLongerKnows() async throws {
        @MainActor final class Host { var hidden = true; var title = "Bot Chat" }
        let host = Host()
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            @MainActor func row() throws -> BighelpJSONValue {
                var row = try #require(Self.session(id: "bot-live").object)
                row["title"] = .string(host.title)
                row["hidden"] = .boolean(host.hidden)
                return .object(row)
            }
            switch operation {
            case .profilesList: return Self.profiles(canonical: "bot-live")
            case .sessionsList:
                return ["sessions": .array([try row()]), "total": .integer(1), "offset": payload["offset"] ?? .integer(0),
                        "limit": .integer(100)]
            case .sessionDetail: return try #require(try row().object)
            case .sessionResume, .sessionActivate: return Self.attached(stored: "bot-live")
            case .sessionUpdate:
                if payload["hidden"] == .boolean(false) { host.hidden = false }
                return payload.merging(["ok": .boolean(true)]) { $1 }
            case .sessionTitle:
                // As Hermes' SessionDB.set_session_title answers: a hidden Bot Chat can't be renamed.
                guard !host.hidden else {
                    throw DirectHermesError.rpcRejected(code: 4022, message: HermesRefusalMessage("This is the bot's canonical Bot Chat"))
                }
                host.title = payload["title"]?.string ?? host.title
                return ["pending": .boolean(false), "title": .string(host.title)]
            default:
                Issue.record("Unexpected \(operation)")
                throw WorkspaceClientError.invalidRequest
            }
        }
        let sessions = Self.client(workspace)
        let botChat = SessionRecord(
            id: try DirectHermesSessionIdentity.appID(owner: try #require(workspace.owner), profileID: "alpha", anchorID: "bot-live"),
            kind: .direct, agentIDs: ["alpha"], title: "Bot Chat")
        let retired = try SessionTitleRules.validated(SessionRecord.retiredBotChatTitle(at: .now))
        try await sessions.rename(botChat, title: retired)
        #expect(host.title == retired)
        #expect(!host.hidden)
    }

    /// When another agent delivers into a Bot Chat Hermes can't tie to a delivery queue, it renames that
    /// chat `Bot Chat (<source> <id>)`, keeps its history and starts a new one. Shown as it is, the old
    /// chat looks like a broken one; it shows as an ordinary chat set aside, like after New Bot Chat.
    @Test func aBotChatHermesSetAsideShowsAsAnOrdinaryChatWithItsHistory() async throws {
        var displaced = try #require(Self.session(id: "bot-old").object)
        displaced["title"] = .string("Bot Chat (Bighelp bot-old)")
        displaced["source"] = .string("bighelp")
        displaced["last_active"] = .number(50)
        var live = try #require(Self.session(id: "local-new").object)
        live["title"] = .string("Bot Chat")
        live["source"] = .string("local")
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles(canonical: "local-new", resolved: "local-new")
            case .sessionsList: return Self.ownershipPage([.object(live), .object(displaced)])
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let records = try await Self.client(workspace).list()
        let aside = try #require(records.first { $0.remoteStoredID == "bot-old" })
        #expect(aside.title == SessionRecord.retiredBotChatTitle(at: Date(timeIntervalSince1970: 50)))
        #expect(!aside.isBotChat)
        #expect(aside.hasAcceptedMessage)
        let current = try #require(records.first { $0.remoteStoredID == "local-new" })
        #expect(current.title == "Bot Chat")
        #expect(current.isBotChat)
    }

    @Test func onlyAChatHermesSetAsideIsRenamedOnScreen() async throws {
        func row(_ id: String, title: String, source: String = "bighelp") throws -> BighelpJSONValue {
            var value = try #require(Self.session(id: id).object)
            value["title"] = .string(title)
            value["source"] = .string(source)
            return .object(value)
        }
        let rows = try [
            row("a", title: "Bot Chat (Bighelp b)"),
            row("c", title: "Bot Chat (notes)"),
            row("d", title: "Bot Chat notes (Bighelp d)"),
            row("e", title: "Bot Chat (tui e)", source: "tui"),
            row("local-new", title: "Bot Chat (Bighelp local-new)"),
        ]
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, _ in
            switch operation {
            case .profilesList: return Self.profiles(canonical: "local-new", resolved: "local-new")
            case .sessionsList: return Self.ownershipPage(rows)
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let records = try await Self.client(workspace).list()
        func title(_ id: String) -> String? { records.first { $0.remoteStoredID == id }?.title }
        #expect(title("a") == SessionRecord.retiredBotChatTitle(at: Date(timeIntervalSince1970: 2)))
        #expect(title("c") == "Bot Chat (notes)")
        #expect(title("d") == "Bot Chat notes (Bighelp d)")
        #expect(title("e") == "Bot Chat (tui e)")
        #expect(title("local-new") == "Bot Chat (Bighelp local-new)")
    }

    /// Without a source Hermes labels the chat "tui" and tells the agent it's in a terminal: no files,
    /// no cards, reminders can't reach anyone. Reopened chats must keep the same label.
    @Test func chatsTellHermesTheyComeFromBighelp() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles(canonical: "root", resolved: "tip")
            case .sessionCreate:
                #expect(payload["source"] == .string("bighelp"))
                return Self.created(stored: "fresh", cwd: "/workspace")
            case .sessionResume:
                #expect(payload["source"] == .string("bighelp"))
                return Self.attached(stored: "tip")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let sessions = Self.client(workspace, folder: { _ in nil }, sink: { _ in })

        _ = try await sessions.createOrdinarySession(profileID: "alpha")
        #expect(workspace.calls.contains { $0.operation == .sessionCreate })
        #expect(DirectHermesReleaseContract.resumeParameters(profile: "alpha", storedID: "tip")["source"] == .string("bighelp"))
    }

    @Test func v1ResumeFallbackUsesCanonicalStoredSourceAndBindsResponse() async throws {
        let workspace = try SessionWorkspaceStub()
        var resumeAttempts = 0
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles(canonical: "root", resolved: "tip")
            case .sessionResume:
                resumeAttempts += 1
                if resumeAttempts == 1 {
                    #expect(payload["source"] == .string("bighelp"))
                    #expect(payload["close_on_disconnect"] == nil)
                    throw WorkspaceClientError.rejected(code: "invalid_params")
                }
                #expect(payload["source"] == nil)
                #expect(payload["close_on_disconnect"] == nil)
                #expect(payload["profile"] == .string("alpha"))
                return Self.attached(stored: "tip")
            default: throw WorkspaceClientError.invalidRequest
            }
        }

        let resolved = try await Self.client(workspace).resolveCanonicalChat(profileID: "alpha")
        guard case .resolved(let session) = resolved else {
            Issue.record("Expected canonical resume fallback to resolve")
            return
        }
        #expect(resumeAttempts == 2)
        #expect(session.coordinate.storedSessionID == "tip")
        #expect(session.coordinate.runtimeSessionID == "runtime")
    }

    /// A project's folder is a deliberate pick. Sent without `cwd_explicit`, Hermes put an agent's own
    /// configured folder first, the chat came back outside the project and every new chat was refused.
    @Test func projectFolderIsSentAsADeliberatePick() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionCreate:
                #expect(payload["cwd"] == .string("/workspace/notes"))
                #expect(payload["cwd_explicit"] == .boolean(true))
                return Self.created(stored: "in-project", cwd: "/workspace/notes")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let sessions = Self.client(workspace, folder: { _ in "/workspace/notes" }, sink: { _ in })

        let created = try await sessions.createOrdinarySession(profileID: "alpha")

        #expect(created.coordinate.storedSessionID == "in-project")
        #expect(created.cwd == "/workspace/notes")
    }

    /// Released Hermes (0.21.5 and older) rejects the flag as an unknown field (4000); the plain request works there.
    @Test func olderHermesWithoutTheFolderFlagStillStartsTheChat() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionCreate:
                // Hermes 0.21.5 and older refuse fields they don't know with JSON-RPC error 4000.
                if payload["cwd_explicit"] != nil { throw DirectHermesError.rpcRejected(code: 4000) }
                #expect(payload["cwd"] == .string("/workspace/notes"))
                return Self.created(stored: "older-host", cwd: "/workspace/notes")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let sessions = Self.client(workspace, folder: { _ in "/workspace/notes" }, sink: { _ in })

        let created = try await sessions.createOrdinarySession(profileID: "alpha")

        #expect(created.coordinate.storedSessionID == "older-host")
        #expect(workspace.calls.filter { $0.operation == .sessionCreate }.count == 2)
    }

    /// A project whose folder is gone from the computer must not lock its agent out of new chats.
    /// Hermes starts such a chat somewhere else; start it again without the project instead.
    @Test func missingProjectFolderStartsTheChatWithoutTheProject() async throws {
        let workspace = try SessionWorkspaceStub()
        workspace.handler = { operation, payload in
            switch operation {
            case .profilesList: return Self.profiles()
            case .sessionCreate:
                if workspace.calls.filter({ $0.operation == .sessionCreate }).count == 1 {
                    #expect(payload["cwd"] == .string("/workspace/gone"))
                    return Self.created(stored: "fell-back", cwd: "/host/launch")
                }
                #expect(payload["cwd"] == nil, "The retry lets the agent's own default folder apply")
                return Self.created(stored: "without-project")
            default: throw WorkspaceClientError.invalidRequest
            }
        }
        let sessions = Self.client(workspace, folder: { _ in "/workspace/gone" }, sink: { _ in })

        let created = try await sessions.createOrdinarySession(profileID: "alpha")

        #expect(created.coordinate.storedSessionID == "without-project")
        #expect(workspace.calls.filter { $0.operation == .sessionCreate }.count == 2)
    }

    /// These used to fall through to "New chat could not be opened. Try again." with no reason.
    @Test func sessionErrorsSayWhatWentWrong() {
        #expect(DirectHermesSessionError.workspaceNotConfirmed.localizedDescription.contains("project"))
        #expect(DirectHermesSessionError.creationUnconfirmed(profileID: "alpha").localizedDescription
            .contains("didn't finish"))
    }

    static func client(_ workspace: SessionWorkspaceStub,
                       folder: DirectHermesSessionCatalogClient.SelectedFolderPath? = nil,
                       sink: DirectHermesSessionCatalogClient.CreationStateChange? = nil) -> DirectHermesSessionCatalogClient {
        DirectHermesSessionCatalogClient(workspace: workspace, owner: workspace.owner!,
                                         currentOwner: { workspace.owner }, selectedFolderPath: folder,
                                         onCreationStateChange: sink, now: { Date(timeIntervalSince1970: 100) })
    }

    static func profiles(canonical: String? = nil, resolved: String? = nil) -> [String: BighelpJSONValue] {
        ["profiles": .array([.object([
            "name": .string("alpha"), "display_name": .string("Alpha"),
            "canonical_session": canonical.map { .object([
                "id": .string($0), "resolved_id": .string(resolved ?? $0), "title": .string("Bot Chat"),
            ]) } ?? .null,
        ])])]
    }

    static func session(id: String, profile: String = "alpha", cwd: String? = nil, pinned: Bool = false) -> BighelpJSONValue {
        var value: [String: BighelpJSONValue] = ["id": .string(id), "profile": .string(profile), "source": .string("tui"),
                 "_lineage_root_id": .string(id), "_lineage_ids": .array([.string(id)]),
                 "title": .string("Session"), "started_at": .number(1), "last_active": .number(2),
                 "message_count": .integer(2), "is_active": .boolean(true), "pinned": .boolean(pinned),
                 "archived": .boolean(false), "preview": .string("A real preview")]
        if let cwd { value["cwd"] = .string(cwd) }
        return .object(value)
    }

    static func activeSession(stored: String, status: String, count: Int = 2) -> BighelpJSONValue {
        .object([
            "id": .string("runtime-live"), "session_key": .string(stored),
            "title": .string("Remote work"), "preview": .string("Live preview"),
            "started_at": .number(1), "last_active": .number(3), "message_count": .integer(count),
            "model": .string("model"), "status": .string(status), "current": .boolean(false),
        ])
    }

    static func project(id: String, name: String) -> [String: BighelpJSONValue] {
        ["id": .string(id), "name": .string(name), "description": .string("Project"),
         "archived": .boolean(false), "folders": .array([
             .object(["path": .string("/workspace"), "label": .string("Workspace"), "is_primary": .boolean(true)])
         ])]
    }
    static func registry(_ id: String) -> BighelpJSONValue {
        .object(["id": .string(id), "resolved_id": .string(id), "title": .string("Bot Chat")])
    }
    static func attached(stored: String, profile: String = "alpha") -> [String: BighelpJSONValue] {
        ["session_id": .string("runtime"), "session_key": .string(stored), "resumed": .string(stored),
         "running": .boolean(false), "info": .object(["profile_name": .string(profile), "model": .string("model")])]
    }
    static func created(stored: String, cwd: String = "/host/default") -> [String: BighelpJSONValue] {
        ["session_id": .string("runtime"), "stored_session_id": .string(stored),
         "message_count": .integer(0), "messages": .array([]),
         "info": .object(["profile_name": .string("alpha"), "model": .string("model"),
                          "cwd": .string(cwd), "lazy": .boolean(true)])]
    }
}

enum SessionFixtureError: Error { case disk }

@MainActor
final class SessionWorkspaceStub: WorkspaceOperationPerforming {
    struct Call {
        let operation: WorkspaceOperation
        let payload: [String: BighelpJSONValue]
    }
    var owner: WorkspaceOwner?
    var capabilities: WorkspaceCapabilities { .init(owner: owner) }
    var calls: [Call] = []
    // Ordinary fixtures have no remote live sessions. Nil delegates the
    // documented active-list operation to a scenario-specific handler.
    var activeSessions: [BighelpJSONValue]? = []
    var replayEpoch = "fixture-process"
    var hasSocketEdits = false
    /// Plugin routes this host's plugin has (`/native/context` features). Ordinary fixtures stand
    /// for a plugin without them, which the real client reports as an unsupported operation.
    var pluginOperations: Set<WorkspaceOperation> = []
    var epochHandler: (@MainActor () async throws -> [String: BighelpJSONValue])?
    var handler: @MainActor (WorkspaceOperation, [String: BighelpJSONValue]) async throws -> [String: BighelpJSONValue] = { _, _ in
        throw WorkspaceClientError.invalidRequest
    }
    init() throws {
        owner = WorkspaceOwner(authority: try .fixture(id: "native-session-test"),
                               authenticationGeneration: UUID(), connectionGeneration: UUID())
    }
    func perform(_ operation: WorkspaceOperation, payload: [String: BighelpJSONValue],
                 owner: WorkspaceOwner) async throws -> [String: BighelpJSONValue] {
        guard owner == self.owner else { throw WorkspaceClientError.ownerChanged }
        if DirectHermesNativePluginClient.supports(operation) {
            guard pluginOperations.contains(operation) else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
            calls.append(.init(operation: operation, payload: payload))
            return try await handler(operation, payload)
        }
        // The real client refuses fields its routes don't list before anything
        // reaches Hermes; a stub that skipped this once hid a new-chat failure.
        _ = try DirectHermesWorkspaceClient.route(operation, payload: payload, openClaw: owner.isOpenClaw)
        calls.append(.init(operation: operation, payload: payload))
        // The socket's own chat edits are newer than the Hermes most fixtures stand for: without
        // `hasSocketEdits` the host answers "method not found" and the app uses the dashboard routes.
        if !hasSocketEdits, [.sessionSetHidden, .sessionArchive, .nativeSessionDelete].contains(operation) {
            throw DirectHermesWorkspaceClient.workspaceError(DirectHermesError.rpcRejected(code: -32601), for: operation)
        }
        if operation == .sessionEvents, payload["session_id"] == .string("") {
            if let epochHandler { return try await epochHandler() }
            return DirectHermesSessionCatalogClientTests.ownershipEmptyReplay(epoch: replayEpoch)
        }
        if operation.rawValue == "session.active_list", let activeSessions {
            return ["sessions": .array(activeSessions)]
        }
        do {
            return try await handler(operation, payload)
        } catch {
            // Handlers throw what Hermes raises; callers see the client's translation.
            throw DirectHermesWorkspaceClient.workspaceError(error, for: operation)
        }
    }
}
