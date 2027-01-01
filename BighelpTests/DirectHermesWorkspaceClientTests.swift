import Foundation
import Testing
@testable import Bighelp

@MainActor
struct DirectHermesWorkspaceClientTests {
    @Test(arguments: [5062, 5061, 5063])
    func onlyProjectGetNotFoundHasRecoverableSelectionMeaning(code: Int) async throws {
        let authority = try WorkspaceAuthority.fixture(id: "project-read-refusal")
        let owner = WorkspaceOwner(authority: authority, authenticationGeneration: UUID(), connectionGeneration: UUID())
        let transport = WorkspaceTransportStub()
        transport.failure = .rpcRejected(code: code)
        let client = DirectHermesWorkspaceClient(rpc: transport, http: transport, owner: owner,
            capabilities: .init(owner: owner), currentOwner: { owner })
        await #expect(throws: WorkspaceClientError.rejected(code: code == 5062 ? "project_not_found" : nil)) {
            _ = try await client.perform(.projectsGet, payload: ["profile": .string("alpha"), "id": .string("p")], owner: owner)
        }
        await #expect(throws: WorkspaceClientError.rejected(code: nil)) {
            _ = try await client.perform(.projectsList, payload: ["profile": .string("alpha")], owner: owner)
        }
    }

    /// A host with a full disk refused every chat with "Hermes rejected this operation."
    /// Hermes' own words reach the alert now, on one short line.
    @Test func aRefusalShowsHermesOwnWords() async throws {
        let authority = try WorkspaceAuthority.fixture(id: "refusal-words")
        let owner = WorkspaceOwner(authority: authority, authenticationGeneration: UUID(), connectionGeneration: UUID())
        let transport = WorkspaceTransportStub()
        transport.failure = .rpcRejected(code: 5000,
            message: HermesRefusalMessage("resume failed:\n  database or disk is full\u{202E}"))
        let client = DirectHermesWorkspaceClient(rpc: transport, http: transport, owner: owner,
            capabilities: .init(owner: owner), currentOwner: { owner })
        do {
            _ = try await client.perform(.projectsList, payload: ["profile": .string("alpha")], owner: owner)
            Issue.record("The refusal was not thrown")
        } catch {
            #expect(error as? WorkspaceClientError == .rejected(code: nil))
            #expect(error.localizedDescription == "Hermes said: resume failed: database or disk is full")
        }
        let long = HermesRefusalMessage(String(repeating: "x", count: 1_000))
        #expect(long.text?.count == HermesRefusalMessage.maximumCharacters && long.text?.hasSuffix("…") == true)
        #expect(HermesRefusalMessage(" \n ").sentence == nil)
        #expect(WorkspaceClientError.rejected(code: nil).localizedDescription == "The computer rejected this operation.")
        // Codes callers act on keep the words too: New Bot Chat's alert said "Check the connection".
        let titleRefused = DirectHermesWorkspaceClient.workspaceError(
            DirectHermesError.rpcRejected(code: 4022, message: HermesRefusalMessage("Title is in use")), for: .sessionTitle)
        #expect(titleRefused as? WorkspaceClientError == .rejected(code: "4022"))
        #expect(HermesRefusalMessage.sentence(in: titleRefused) == "Hermes said: Title is in use")
    }

    @Test func nativeCreationOptionsRouteWithoutSelectiveFlags() throws {
        for operation in [WorkspaceOperation.profilesCreate, .profilesClone] {
            let payload: [String: BighelpJSONValue] = [
                "name": .string("new-agent"), "clone_from": .string("source"),
                "no_skills": .boolean(false), "clone_all": .boolean(false),
                "mirror_credentials": .boolean(false), "no_alias": .boolean(true)
            ]
            #expect(try DirectHermesWorkspaceClient.route(operation, payload: payload) == .rpc("profiles.create", payload))
            #expect(throws: WorkspaceClientError.invalidRequest) {
                try DirectHermesWorkspaceClient.route(operation,
                    payload: payload.merging(["clone_skills": .boolean(true)]) { _, value in value })
            }
        }
    }

    @Test(arguments: [4000, 4001])
    func canonicalCreateRefusalKeepsInvalidParamsCode(code: Int) {
        let error = DirectHermesWorkspaceClient.workspaceError(
            DirectHermesError.rpcRejected(code: code, message: HermesRefusalMessage("invalid_params")),
            for: .sessionCreate
        )
        #expect(error as? WorkspaceClientError == .rejected(code: "invalid_params", message: HermesRefusalMessage("invalid_params")))
    }

    @Test(arguments: [WorkspaceOperation.sessionCreate, .sessionResume])
    func missingSessionDoesNotTriggerAParameterRetry(operation: WorkspaceOperation) {
        let reason = HermesRefusalMessage("not_found")
        let error = DirectHermesWorkspaceClient.workspaceError(
            DirectHermesError.rpcRejected(code: 4001, message: reason), for: operation
        )
        #expect(error as? WorkspaceClientError == .rejected(code: nil, message: reason))
    }

    @Test(arguments: [true, false])
    func onlyLegacyHostsReceiveTheEmptyReplayProbe(canonical: Bool) async throws {
        let owner = WorkspaceOwner(authority: try .fixture(id: "epoch-probe"), authenticationGeneration: UUID(),
                                   connectionGeneration: UUID())
        let transport = WorkspaceTransportStub()
        transport.hasSessionAuthority = canonical
        let client = DirectHermesWorkspaceClient(rpc: transport, http: transport, owner: owner,
            capabilities: .init(owner: owner), currentOwner: { owner })
        let probe: [String: BighelpJSONValue] = ["session_id": .string(""), "last_seen": .integer(0)]
        if canonical {
            await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
                _ = try await client.perform(.sessionEvents, payload: probe, owner: owner)
            }
            #expect(transport.rpcRequests.isEmpty)
        } else {
            _ = try await client.perform(.sessionEvents, payload: probe, owner: owner)
            #expect(transport.rpcRequests.map(\.params) == [probe])
        }
        let scope: [String: BighelpJSONValue] = ["profile": .string("studio"), "session_id": .string("live")]
        let replay = scope.merging(["last_seen": .integer(3)]) { _, new in new }
        _ = try await client.perform(.sessionEvents, payload: replay, owner: owner)
        _ = try await client.perform(.sessionActivate, payload: scope, owner: owner)
        #expect(transport.rpcRequests.suffix(2).map(\.method) ==
                ["session.events.since", canonical ? "session.resume" : "session.activate"])
        #expect(transport.rpcRequests.suffix(2).map(\.params) == [replay, scope])
    }

    @Test func ownerChangeDuringUnknownActivationPreventsFallback() async throws {
        let owner = WorkspaceOwner(authority: try .fixture(id: "snapshot"), authenticationGeneration: UUID(),
                                   connectionGeneration: UUID())
        var current: WorkspaceOwner? = owner
        let transport = WorkspaceTransportStub()
        transport.onRequest = { current = nil }
        transport.failure = .rpcRejected(code: -32601)
        let client = DirectHermesWorkspaceClient(rpc: transport, http: transport, owner: owner,
            capabilities: .init(owner: owner), currentOwner: { current })
        await #expect(throws: WorkspaceClientError.ownerChanged) {
            _ = try await client.perform(.sessionActivate, payload: [
                "session_id": .string("live"), "profile": .string("studio"),
            ], owner: owner)
        }
        #expect(transport.rpcRequests.map(\.method) == ["session.activate"])
    }

    @Test func fastModeUsesExplicitSessionOrDefaultScope() throws {
        let session: [String: BighelpJSONValue] = [
            "profile": .string("studio"), "session_id": .string("runtime-chat"),
            "key": .string("fast"), "value": .string("on"), "scope": .string("session")
        ]
        #expect(try DirectHermesWorkspaceClient.route(.configSet, payload: session) == .rpc("config.set", session))
        let defaults: [String: BighelpJSONValue] = [
            "profile": .string("studio"), "key": .string("fast"),
            "value": .string("off"), "scope": .string("global")
        ]
        #expect(try DirectHermesWorkspaceClient.route(.configSet, payload: defaults) == .rpc("config.set", defaults))
        #expect(throws: WorkspaceClientError.invalidRequest) {
            try DirectHermesWorkspaceClient.route(.configSet, payload: ["key": .string("fast"), "value": .string("on")])
        }
        #expect(throws: WorkspaceClientError.invalidRequest) {
            try DirectHermesWorkspaceClient.route(.configSet, payload: session.merging(["scope": .string("global")]) { _, new in new })
        }
    }

    /// Code mode's YOLO mode turns on Hermes' session flag before the first message. Only
    /// one session's flag: never the agent's default, never without a profile.
    @Test func yoloIsOneSessionsFlag() throws {
        let session: [String: BighelpJSONValue] = [
            "profile": .string("studio"), "session_id": .string("runtime-chat"),
            "key": .string("yolo"), "value": .string("on"), "scope": .string("session")
        ]
        #expect(try DirectHermesWorkspaceClient.route(.configSet, payload: session) == .rpc("config.set", session))
        let off = session.merging(["value": .string("off")]) { _, new in new }
        #expect(try DirectHermesWorkspaceClient.route(.configSet, payload: off) == .rpc("config.set", off))
        for refused in [
            session.merging(["scope": .string("global")]) { _, new in new },
            session.filter { $0.key != "session_id" },
            session.filter { $0.key != "profile" },
            session.merging(["value": .string("always")]) { _, new in new },
        ] {
            #expect(throws: WorkspaceClientError.invalidRequest) {
                try DirectHermesWorkspaceClient.route(.configSet, payload: refused)
            }
        }
    }

    @Test func firstCanonicalBirthUsesExplicitNativeRegistryAndPersistenceOperations() throws {
        let lookup: [String: BighelpJSONValue] = [
            "profile": .string("studio"), "title": .string("Bot Chat"), "include_hidden": .boolean(true),
        ]
        #expect(try DirectHermesWorkspaceClient.route(.nativeSessionList, payload: lookup) == .rpc("session.list", lookup))
        let create: [String: BighelpJSONValue] = [
            "profile": .string("studio"), "title": .string("Bot Chat"),
            "hidden": .boolean(true), "follow_profile_config": .boolean(true),
            "cwd": .string("/workspace/notes"), "cwd_explicit": .boolean(true), "source": .string("bighelp"),
            // #440: one key per logical create, so a retry after a lost reply gets the same session.
            "idempotency_key": .string("6f1c0d5e-3b7a-4c1e-9f2a-1d2b3c4d5e6f"),
        ]
        #expect(try DirectHermesWorkspaceClient.route(.sessionCreate, payload: create) == .rpc("session.create", create))
        let title: [String: BighelpJSONValue] = ["session_id": .string("live"), "title": .string("Bot Chat")]
        #expect(try DirectHermesWorkspaceClient.route(.sessionTitle, payload: title) == .rpc("session.title", title))
    }

    @Test func canonicalResumeUsesNativeCoordinatesAndTheBighelpSource() throws {
        let payload: [String: BighelpJSONValue] = [
            "profile": .string("studio"), "session_id": .string("canonical"),
            "defer_history": .boolean(true), "omit_messages": .boolean(true), "source": .string("bighelp"),
        ]
        #expect(try DirectHermesWorkspaceClient.route(.sessionResume, payload: payload) == .rpc("session.resume", payload))
        #expect(throws: WorkspaceClientError.invalidRequest) {
            try DirectHermesWorkspaceClient.route(.sessionResume,
                payload: payload.merging(["cwd": .string("/elsewhere")]) { _, value in value })
        }
    }

    @Test func liveAndStoredSessionInventoriesMergeWithoutDroppingOpenChats() throws {
        let live: [BighelpJSONValue] = [
            .object(["id": .string("open-chat"), "title": .string("Live title"), "source": .string("gui")]),
            .object(["id": .string("live-only"), "title": .string("Still running"), "source": .string("gui")]),
        ]
        let stored: [BighelpJSONValue] = [
            // Stored rows carry the durable picker metadata and win for a duplicate.
            .object(["id": .string("open-chat"), "resolved_id": .string("open-chat"),
                     "title": .string("Stored title"), "source": .string("gui")]),
            .object(["id": .string("closed-chat"), "resolved_id": .string("closed-chat"),
                     "title": .string("Closed title"), "source": .string("gui")]),
        ]

        let summaries = DirectHermesWorkspaceStore.mergedSessionSummaries(
            live: live, stored: stored, profile: "studio")
        #expect(summaries.map(\.storedID) == ["open-chat", "live-only", "closed-chat"])
        #expect(summaries.first(where: { $0.storedID == "open-chat" })?.title == "Stored title")
    }

    @Test func nativeGroupsNeverReceiveClientPersonOrLinkMetadata() throws {
        let payload: [String: BighelpJSONValue] = [
            "room_id": .string("room"), "event_id": .string("event"),
            "payload": .object(["text": .string("Hello"), "thread_id": .string("main")]),
        ]
        #expect(try DirectHermesWorkspaceClient.route(.groupsSend, payload: payload) == .rpc("groups.send", payload))
        #expect(throws: WorkspaceClientError.invalidRequest) {
            try DirectHermesWorkspaceClient.route(.groupsSend,
                payload: payload.merging(["groupsResultVersion": .integer(1)]) { _, value in value })
        }
        #expect(throws: WorkspaceClientError.invalidRequest) {
            try DirectHermesWorkspaceClient.route(.groupsSend,
                payload: payload.merging(["person": .string("Local display")]) { _, value in value })
        }
    }

    @Test func processScopedRoutesRejectAnIgnoredProfileSelector() {
        for operation in [WorkspaceOperation.memoryGet, .webhooksList, .systemStatus, .logsList] {
            #expect(throws: WorkspaceClientError.invalidRequest) {
                try DirectHermesWorkspaceClient.route(operation, payload: ["profile": .string("foreign")])
            }
        }
    }

    @Test func arbitraryConfigurationAndTraversalAreRejectedBeforeNetworking() {
        #expect(throws: WorkspaceClientError.invalidRequest) {
            try DirectHermesWorkspaceClient.route(.configSet,
                payload: ["key": .string("approval_mode"), "value": .string("off")])
        }
        #expect(throws: WorkspaceClientError.invalidRequest) {
            try DirectHermesWorkspaceClient.route(.configSet,
                payload: ["key": .string("model"), "value": .string("model-id")])
        }
        #expect(throws: WorkspaceClientError.invalidRequest) {
            try DirectHermesWorkspaceClient.route(.sessionHistory,
                payload: ["session_id": .string("../env"), "profile": .string("default")])
        }
    }

    @Test func bareToolsetArrayIsWrappedWithoutInventingPagination() async throws {
        let authority = try WorkspaceAuthority.fixture(id: "test-host")
        let owner = WorkspaceOwner(authority: authority, authenticationGeneration: UUID(), connectionGeneration: UUID())
        let transport = WorkspaceTransportStub()
        transport.result = .array([.object(["name": .string("terminal")])])
        let client = DirectHermesWorkspaceClient(rpc: transport, http: transport, owner: owner,
                                                 capabilities: .init(owner: owner), currentOwner: { owner })
        let result = try await client.perform(.toolsetsList, payload: ["profile": .string("studio")], owner: owner)
        #expect(result == ["toolsets": transport.result])
        #expect(transport.httpRequests.first?.path == "/api/tools/toolsets")
        #expect(transport.httpRequests.first?.query == [URLQueryItem(name: "profile", value: "studio")])
    }

    @Test func existingDashboardSessionEnvelopesRemainSupportedWithoutFabricatingPagination() async throws {
        let authority = try WorkspaceAuthority.fixture(id: "test-host")
        let owner = WorkspaceOwner(authority: authority, authenticationGeneration: UUID(), connectionGeneration: UUID())
        let transport = WorkspaceTransportStub()
        let row: BighelpJSONValue = .object(["id": .string("stored-session"), "profile": .string("studio"), "started_at": .integer(1700000000)])
        let client = DirectHermesWorkspaceClient(rpc: transport, http: transport, owner: owner,
                                                capabilities: .init(owner: owner), currentOwner: { owner })
        transport.result = .object(["sessions": .array([row]), "total": .integer(1), "limit": .integer(100), "offset": .integer(0)])
        let list = try await client.perform(.sessionsList, payload: ["profile": .string("studio"), "limit": .integer(100), "offset": .integer(0)], owner: owner)
        #expect(list["sessions"] == .array([row]))
        #expect(list["has_more"] == nil)
        #expect(list["total"] == .integer(1))
        transport.result = row
        let detail = try await client.perform(.sessionDetail, payload: ["profile": .string("studio"), "session_id": .string("stored-session")], owner: owner)
        #expect(detail == row.object)
        transport.result = .object(["sessions": .array([.object(["id": .string("foreign"), "profile": .string("another-profile")])]), "total": .integer(1), "limit": .integer(100), "offset": .integer(0)])
        await #expect(throws: WorkspaceClientError.invalidResponse) {
            try await client.perform(.sessionsList, payload: ["profile": .string("studio")], owner: owner)
        }
    }

    @Test func officialSessionListEnvelopeIsNormalizedForNativeCatalogConsumers() async throws {
        let authority = try WorkspaceAuthority.fixture(id: "test-host")
        let owner = WorkspaceOwner(authority: authority, authenticationGeneration: UUID(), connectionGeneration: UUID())
        let transport = WorkspaceTransportStub()
        let row: BighelpJSONValue = .object([
            "id": .string("stored-session"),
            "source": .string("api_server"),
            "started_at": .string("2026-09-13T12:00:00Z"),
        ])
        transport.result = .object([
            "object": .string("list"),
            "data": .array([row]),
            "limit": .integer(100),
            "offset": .integer(0),
            "has_more": .boolean(false),
        ])
        let client = DirectHermesWorkspaceClient(
            rpc: transport, http: transport, owner: owner,
            capabilities: .init(owner: owner), currentOwner: { owner }
        )

        let result = try await client.perform(
            .sessionsList,
            payload: ["profile": .string("studio"), "limit": .integer(100), "offset": .integer(0)],
            owner: owner
        )

        #expect(result["sessions"]?.array == [
            .object([
                "id": .string("stored-session"),
                "source": .string("api_server"),
                "started_at": .string("2026-09-13T12:00:00Z"),
                "profile": .string("studio"),
            ])
        ])
        #expect(result["limit"]?.integer == 100)
        #expect(result["offset"]?.integer == 0)
        #expect(result["has_more"]?.boolean == false)
        #expect(result["total"] == nil)
    }

    @Test func officialSessionDetailEnvelopeIsNormalizedWithRequestedProfileContext() async throws {
        let authority = try WorkspaceAuthority.fixture(id: "test-host")
        let owner = WorkspaceOwner(authority: authority, authenticationGeneration: UUID(), connectionGeneration: UUID())
        let transport = WorkspaceTransportStub()
        transport.result = .object([
            "object": .string("hermes.session"),
            "session": .object([
                "id": .string("stored-session"),
                "cwd": .string("/workspace/notes"),
            ]),
        ])
        let client = DirectHermesWorkspaceClient(
            rpc: transport, http: transport, owner: owner,
            capabilities: .init(owner: owner), currentOwner: { owner }
        )

        let result = try await client.perform(
            .sessionDetail,
            payload: ["profile": .string("studio"), "session_id": .string("stored-session")],
            owner: owner
        )

        #expect(result["id"]?.string == "stored-session")
        #expect(result["cwd"]?.string == "/workspace/notes")
        #expect(result["profile"]?.string == "studio")
        #expect(result["object"] == nil)
    }

    @Test func directCommandCatalogLoadsOfficialSkillsForImmediateSlashFiltering() async throws {
        let authority = try WorkspaceAuthority.fixture(id: "test-host")
        let owner = WorkspaceOwner(authority: authority, authenticationGeneration: UUID(), connectionGeneration: UUID())
        let transport = WorkspaceTransportStub()
        let helpPair: BighelpJSONValue = .array([.string("/help"), .string("Show available commands")])
        let pluginPair: BighelpJSONValue = .array([.string("/lint"), .string("Lint the current project")])
        let skillPair: BighelpJSONValue = .array([.string("/calendar-sync"), .string("Synchronize a calendar")])
        transport.result = .object([
            "pairs": .array([helpPair, pluginPair, skillPair]),
            "canon": .object([
                "/help": .string("/help"), "/h": .string("/help"),
            ]),
            "commands": .object([
                "/help": .object(["argument_mode": .string("options")]),
                "/lint": .object(["argument_mode": .string("text")]),
            ]),
            "categories": .array([
                .object(["name": .string("Info"), "pairs": .array([helpPair])]),
                .object(["name": .string("Plugin commands"), "pairs": .array([pluginPair])]),
            ]),
            // Skill IDs are returned by Hermes as the slash key. Keep this
            // exact invocation ID so autocomplete does not silently rewrite it.
            "skills": .object([
                "/calendar-sync": .object([
                    "usage": .integer(0), "origin": .string("local"),
                ])
            ]),
            "skill_count": .integer(1),
            "warning": .string(""),
        ])
        let workspace = DirectHermesWorkspaceClient(
            rpc: transport, http: transport, owner: owner,
            capabilities: .init(owner: owner), currentOwner: { owner }
        )
        let client = DirectHermesSlashCommandCatalogClient(
            workspace: workspace, owner: owner, currentOwner: { owner }
        )
        let model = SlashCommandCatalogModel(sessionID: "visible-session", agentID: "studio", client: client)

        await model.loadIfNeeded(for: "/")

        #expect(transport.rpcRequests.count == 1)
        #expect(transport.rpcRequests.first?.method == "commands.catalog")
        #expect(transport.rpcRequests.first?.params == [
            "session_id": .string("visible-session"), "profile": .string("studio")
        ])
        #expect(model.commands.map(\.name) == ["help", "lint", "calendar-sync"])
        #expect(model.commands.first?.aliases == ["h"])
        #expect(model.commands.first?.argumentMode == .options)
        #expect(model.commands[1].source == .plugin)
        #expect(model.commands[2].name == "calendar-sync")
        #expect(model.commands[2].source == .skill)
        #expect(model.commands[2].category == "Skills")
        #expect(model.index.suggestions(for: "/").map(\.name) == ["help", "lint", "calendar-sync"])
        #expect(model.index.suggestions(for: "/calendar").map(\.name) == ["calendar-sync"])
    }

    @Test func oneUnusableCatalogEntryDoesNotHideTheOtherCommands() async throws {
        let authority = try WorkspaceAuthority.fixture(id: "test-host")
        let owner = WorkspaceOwner(authority: authority, authenticationGeneration: UUID(), connectionGeneration: UUID())
        let transport = WorkspaceTransportStub()
        let longDescription = String(repeating: "Route work across several apps. ", count: 12)
        transport.result = .object([
            "pairs": .array([
                .array([.string("/help"), .string("Show available commands")]),
                // A skill whose author wrote a long description.
                .array([.string("/wordy-skill"), .string(longDescription)]),
                .array([.string("/multi-line"), .string("First line\nSecond line")]),
                // Names the composer can't insert are left out.
                .array([.string("no-slash"), .string("Missing its slash")]),
                .array([.string("/has space"), .string("Space in the name")]),
                .array([.string("/empty-description"), .string("")]),
            ]),
            "skills": .object([
                "/wordy-skill": .object(["usage": .integer(0), "origin": .string("local")]),
            ]),
            "warning": .string(""),
        ])
        let workspace = DirectHermesWorkspaceClient(
            rpc: transport, http: transport, owner: owner,
            capabilities: .init(owner: owner), currentOwner: { owner }
        )
        let client = DirectHermesSlashCommandCatalogClient(
            workspace: workspace, owner: owner, currentOwner: { owner }
        )
        let model = SlashCommandCatalogModel(sessionID: "visible-session", agentID: "studio", client: client)

        await model.loadIfNeeded(for: "/")

        #expect(model.errorMessage == nil)
        #expect(model.commands.map(\.name) == ["help", "wordy-skill", "multi-line", "empty-description"])
        let wordy = try #require(model.commands.first { $0.name == "wordy-skill" })
        #expect(wordy.description.count == DirectHermesSlashCommandCatalogClient.maximumDescriptionLength)
        #expect(wordy.description.hasSuffix("…"))
        #expect(wordy.source == .skill)
        #expect(model.commands.first { $0.name == "multi-line" }?.description == "First line Second line")
        #expect(model.commands.first { $0.name == "empty-description" }?.description == "Command")
    }

    @Test func replacedOwnerCannotCommitOrRetryAnOldResult() async throws {
        let authority = try WorkspaceAuthority.fixture(id: "test-host")
        let owner = WorkspaceOwner(authority: authority, authenticationGeneration: UUID(), connectionGeneration: UUID())
        var current: WorkspaceOwner? = owner
        let transport = WorkspaceTransportStub()
        transport.onRequest = { current = nil }
        let client = DirectHermesWorkspaceClient(rpc: transport, http: transport, owner: owner,
                                                 capabilities: .init(owner: owner), currentOwner: { current })
        await #expect(throws: WorkspaceClientError.ownerChanged) {
            try await client.perform(.groupsStop, payload: ["room_id": .string("room")], owner: owner)
        }
        #expect(transport.rpcCount == 1)
    }
}

/// `commands.catalog` on Hermes v1.0.3, answered as a real gateway did (#1144): only `profile` and `session_id`,
/// and only a session it holds.
@MainActor
struct HermesV1SlashCatalogTests {
    private func makeClient(_ transport: WorkspaceTransportStub) throws -> DirectHermesSlashCommandCatalogClient {
        let owner = WorkspaceOwner(authority: try .fixture(id: "test-host"), authenticationGeneration: UUID(),
                                   connectionGeneration: UUID())
        transport.result = .object(["pairs": .array([.array([.string("/compress"), .string("Compress")])])])
        transport.refusal = { _, params in
            if !Set(params.keys).isSubset(of: ["profile", "session_id"]) {
                return .rpcRejected(code: 4001, message: .init("invalid_params"))
            }
            if let session = params["session_id"]?.string, session != "local-1" {
                return .rpcRejected(code: 4001, message: .init("not_found"))
            }
            return nil
        }
        return DirectHermesSlashCommandCatalogClient(
            workspace: DirectHermesWorkspaceClient(rpc: transport, http: transport, owner: owner,
                                                   capabilities: .init(owner: owner), currentOwner: { owner }),
            owner: owner, currentOwner: { owner })
    }

    @Test func theChatsOwnIDNeverHidesTheAgentsCommands() async throws {
        let transport = WorkspaceTransportStub()
        let commands = try await makeClient(transport).catalog(sessionID: "app-chat-id", agentID: "studio")
        #expect(commands.map(\.name) == ["compress"])
        #expect(transport.rpcRequests.map(\.params) == [
            ["profile": .string("studio"), "session_id": .string("app-chat-id")], ["profile": .string("studio")],
        ])
    }

    @Test func aNewChatInAFolderStillGetsItsCommands() async throws {
        let transport = WorkspaceTransportStub()
        let commands = try await makeClient(transport).draftCatalog(agentID: "studio", folder: "/work/site")
        #expect(commands.map(\.name) == ["compress"])
        #expect(transport.rpcRequests.map(\.params) == [
            ["profile": .string("studio"), "cwd": .string("/work/site")], ["profile": .string("studio")],
        ])
    }

    /// A lost connection isn't a refusal: it keeps its own error and is never asked again without the chat.
    @Test func onlyARefusalDropsTheScope() async throws {
        let transport = WorkspaceTransportStub()
        let client = try makeClient(transport)
        transport.failure = .notConnected
        await #expect(throws: (any Error).self) { try await client.catalog(sessionID: "local-1", agentID: "studio") }
        #expect(transport.rpcRequests.count == 1)
    }

    /// The list follows the chat onto its Hermes session, so the project's own skills come in.
    @Test func theListAsksForTheSessionTheChatIsAttachedTo() async throws {
        let transport = WorkspaceTransportStub()
        let model = SlashCommandCatalogModel(sessionID: "app-chat-id", agentID: "studio", client: try makeClient(transport))
        var attached: String?
        model.hermesSessionID = { attached }
        await model.loadIfNeeded(for: "/")
        #expect(model.errorMessage == nil)
        attached = "local-1"
        await model.loadIfNeeded(for: "/co")
        await model.loadIfNeeded(for: "/com")
        #expect(transport.rpcRequests.map { $0.params["session_id"]?.string } == ["app-chat-id", nil, "local-1"])
        #expect(model.commands.map(\.name) == ["compress"])
    }
}

@MainActor
private final class WorkspaceTransportStub: DirectHermesRPC, DirectHermesAuthenticatedHTTP {
    struct RPCRequest {
        let method: String
        let params: [String: BighelpJSONValue]
    }

    var onEvent: ((DirectHermesEvent) -> Void)?
    var hasSessionAuthority = false
    var onRequest: (() -> Void)?
    var result: BighelpJSONValue = .object([:])
    var failure: DirectHermesError?
    var refusal: ((String, [String: BighelpJSONValue]) -> DirectHermesError?)?
    var httpRequests: [DirectHermesHTTPRequest] = []
    var rpcRequests: [RPCRequest] = []
    var rpcCount = 0
    func request(_ method: String, params: [String: BighelpJSONValue]) async throws -> BighelpJSONValue {
        rpcCount += 1
        rpcRequests.append(RPCRequest(method: method, params: params))
        onRequest?()
        if let failure { throw failure }
        if let refused = refusal?(method, params) { throw refused }
        return result
    }
    func request(_ request: DirectHermesHTTPRequest) async throws -> BighelpJSONValue {
        httpRequests.append(request)
        onRequest?()
        return result
    }
    func disconnect() async {}
}
