import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawWorkspaceTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    private let directory: JSON = .object(["defaultId": .string("studio"), "agents": .array([
        .object(["id": .string("main"), "name": .string("Other")]),
        .object(["id": .string("studio"), "workspace": .string("/srv/studio"),
                 "model": .object(["primary": .string("router/vendor/model")])]),
        .object(["id": .string("default")])
    ])])

    @Test func mapsDefaultAndCanonicalSessionByIdentity() async throws {
        let workspace = OpenClawWorkspace { method, params in
            #expect(method == "agents.list")
            #expect(params.isEmpty)
            return directory
        }
        workspace.canonicalSessions["default"] = "stored-1"
        let result = try await workspace.rpc("profiles.list", ["include_sessions": .boolean(true)])
        let agents = try #require(result?.object?["profiles"]?.array)
        #expect(agents.compactMap { $0.object?["name"]?.string } == ["main", "default", "oc.default"])
        #expect(agents[1].object?["canonical_session"]?.object?["id"] == .string("stored-1"))
        #expect(try await workspace.agentID("default") == "studio")
        #expect(try await workspace.profile("default") == "oc.default")
        await #expect(throws: WorkspaceClientError.rejected(code: "profile_unavailable")) {
            try await workspace.agentID("unknown")
        }
    }

    @Test func rejectsSilentReassignmentAndUnrecognizedOperations() async throws {
        var calls = 0
        let workspace = OpenClawWorkspace { method, _ in
            calls += 1
            #expect(method == "agents.list")
            if calls == 1 { return directory }
            return .object(["defaultId": .string("main"), "agents": .array([.object(["id": .string("main")])])])
        }
        _ = try await workspace.rpc("profiles.list", [:])
        await #expect(throws: WorkspaceClientError.ownerChanged) {
            try await workspace.rpc("profiles.list", [:])
        }
        #expect(try await workspace.rpc("config.patch", [:]) == nil)
        #expect(try await workspace.http(.init(path: "/api/config/raw", method: .put)) == nil)
        #expect(calls == 2)
    }

    @Test func scopesPresentationAndRejectsStaleRevisions() async throws {
        let workspace = OpenClawWorkspace { _, _ in directory }
        let change: Object = ["name": .string("default"),
            "ui_meta": .object(["hermes-bots": .object(["title": .string("Team")])]),
            "ui_meta_expected_revisions": .object(["hermes-bots": .integer(0)])]
        let applied = try await workspace.rpc("profiles.configure", change)
        #expect(applied?.object?["applied"]?.object?["ui_meta"] == .boolean(true))
        let conflict = try await workspace.rpc("profiles.configure", change)
        #expect(conflict?.object?["applied"]?.object?["ui_meta"] == .boolean(false))
        let agents = try await workspace.rpc("profiles.list", [:])?.object?["profiles"]?.array
        #expect(agents?[1].object?["ui_meta_revisions"]?.object?["hermes-bots"] == .integer(1))
        #expect(agents?[0].object?["ui_meta_revisions"]?.object?["hermes-bots"] == .integer(0))
    }

    @Test func implicitAgentEditsSurviveReconnectWithoutPluginOrConfigurationChanges() async throws {
        let scope = UUID().uuidString
        let key = "bighelp.openclaw.display." + Data(scope.utf8).base64EncodedString() + ".studio"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let call: OpenClawWorkspace.Call = { method, _ in
            #expect(method == "agents.list")
            return directory
        }
        let first = OpenClawWorkspace(scope: scope, call: call)
        first.canRenameAgents = true
        let change: Object = ["name": .string("default"), "description": .string("Planner"),
            "ui_meta": .object(["hermes-bots": .object(["title": .string("Sky"), "description": .string("")])]),
            "ui_meta_expected_revisions": .object(["hermes-bots": .integer(0)])]
        let result = try await first.rpc("profiles.configure", change)
        #expect(result?.object?["applied"]?.object?["description"] == .boolean(true))
        let next = OpenClawWorkspace(scope: scope, call: call)
        let row = try await next.rpc("profiles.list", [:])?.object?["profiles"]?.array?[1].object
        #expect(row?["display_name"] == .string("Sky"))
        #expect(row?["description"] == .string("Planner"))
        #expect(row?["ui_meta"]?.object?["hermes-bots"]?.object?["description"] == .string(""))
        let other = OpenClawWorkspace(scope: UUID().uuidString, call: call)
        let isolated = try await other.rpc("profiles.list", [:])?.object?["profiles"]?.array?[1].object
        #expect(isolated?["display_name"] == .string("studio"))
        #expect(isolated?["description"] == .string(""))
    }

    @Test func administratorRenamesOnlySelectedAgentAndReadsBackTheGatewayName() async throws {
        var name = "Other"
        var updates = 0
        let workspace = OpenClawWorkspace { method, params in
            if method == "agents.list" {
                return .object(["defaultId": .string("main"), "agents": .array([
                    .object(["id": .string("main"), "name": .string(name)]),
                    .object(["id": .string("default"), "name": .string("Different agent")])
                ])])
            }
            #expect(method == "agents.update")
            #expect(params == ["agentId": .string("main"), "name": .string("Editor")])
            updates += 1
            name = "Editor"
            return .object(["ok": .boolean(true), "agentId": .string("main")])
        }
        workspace.canRenameAgents = true
        let change: Object = ["name": .string("default"),
            "ui_meta": .object(["hermes-bots": .object(["title": .string("Editor"), "hidden": .boolean(true)])]),
            "ui_meta_expected_revisions": .object(["hermes-bots": .integer(0)])]
        _ = try await workspace.rpc("profiles.configure", change)
        let stale = try await workspace.rpc("profiles.configure", change)
        #expect(stale?.object?["applied"]?.object?["ui_meta"] == .boolean(false))
        _ = try await workspace.rpc("profiles.configure", ["name": .string("default"), "description": .string("Writer")])
        #expect(updates == 1)
        name = "Changed on Gateway"
        let rows = try await workspace.rpc("profiles.list", [:])?.object?["profiles"]?.array
        #expect(rows?[0].object?["display_name"] == .string(name))
        #expect(rows?[0].object?["ui_meta"]?.object?["hermes-bots"]?.object?["hidden"] == .boolean(true))
        #expect(rows?[1].object?["display_name"] == .string("Different agent"))
    }

    @Test func refusedFileAccessAndUnconfirmedRenameNeverLookSuccessful() async throws {
        let workspace = OpenClawWorkspace { method, _ in
            if method == "agents.list" { return directory }
            if method == "agents.files.get" { throw DirectHermesError.rpcRejected(code: 4030) }
            #expect(method == "agents.update")
            return .object(["ok": .boolean(true), "agentId": .string("main")])
        }
        workspace.canRenameAgents = true
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            try await workspace.http(.init(path: "/api/profiles/main/soul", method: .get))
        }
        await #expect(throws: WorkspaceClientError.outcomeUnknown) {
            try await workspace.rpc("profiles.configure", ["name": .string("main"),
                "ui_meta": .object(["hermes-bots": .object(["title": .string("Editor")])]),
                "ui_meta_expected_revisions": .object(["hermes-bots": .integer(0)])])
        }
        let original = try await workspace.rpc("profiles.list", [:])?.object?["profiles"]?.array?[0].object
        #expect(original?["display_name"] == .string("Other"))
        #expect(original?["ui_meta_revisions"]?.object?["hermes-bots"] == .integer(0))
    }

    @Test func writesSoulWithObservedAgentAndWorkspacePreconditions() async throws {
        var writes = 0
        let workspace = OpenClawWorkspace { method, params in
            if method == "agents.list" { return directory }
            #expect(params["agentId"] == .string("studio"))
            #expect(params["name"] == .string("SOUL.md"))
            let file: JSON = .object(["name": .string("SOUL.md"), "content": .string("Before"),
                "missing": .boolean(false), "hash": .string("revision")])
            if method == "agents.files.get" {
                return .object(["agentId": .string("studio"), "file": file, "workspace": .string("/srv/studio")])
            }
            #expect(method == "agents.files.set")
            #expect(params["expectedHash"] == .string("revision"))
            #expect(params["expectedWorkspace"] == .string("/srv/studio"))
            #expect(params["content"] == .string("After"))
            writes += 1
            return .object(["ok": .boolean(true), "agentId": .string("studio"), "file": file])
        }
        let result = try await workspace.http(.init(path: "/api/profiles/default/soul", method: .put,
            body: ["content": .string("After"), "expected_content": .string("Before")]))
        #expect(result?.object?["ok"] == .boolean(true))
        #expect(writes == 1)
    }

    /// The editor opened "Before". Another client's save landed since, so this edit is older than the file.
    @Test func anOlderSoulEditNeverReplacesANewerFile() async throws {
        var writes = 0
        var refusesWrite = false
        var saved = "Saved on another device"
        let workspace = OpenClawWorkspace { method, _ in
            if method == "agents.list" { return directory }
            let file: JSON = .object(["name": .string("SOUL.md"), "content": .string(saved),
                "missing": .boolean(false), "hash": .string("newer")])
            if method == "agents.files.set" {
                writes += 1
                if refusesWrite { throw DirectHermesError.rpcRejected(code: 4091) }
            }
            return .object(["ok": .boolean(true), "agentId": .string("studio"), "file": file,
                            "workspace": .string("/srv/studio")])
        }
        let edit = DirectHermesHTTPRequest(path: "/api/profiles/default/soul", method: .put,
            body: ["content": .string("After"), "expected_content": .string("Before")])
        await #expect(throws: WorkspaceClientError.conflict) { try await workspace.http(edit) }
        #expect(writes == 0)
        // The same, when that save lands between the app's own read and its write.
        saved = "Before"
        refusesWrite = true
        await #expect(throws: WorkspaceClientError.conflict) { try await workspace.http(edit) }
        #expect(writes == 1)
    }

    @Test func modelOptionsRetainQualifiedNamesAndHonorPolicy() async throws {
        let workspace = OpenClawWorkspace { method, params in
            if method == "agents.list" { return directory }
            #expect(method == "models.list")
            #expect(params["view"] == .string("default"))
            #expect(params["agentId"] == .string("studio"))
            return .object(["models": .array([
                .object(["id": .string("vendor/model"), "provider": .string("router"),
                         "available": .boolean(true), "supportsFastMode": .boolean(true)]),
                .object(["id": .string("restricted"), "provider": .string("router"),
                         "manualSelectionAllowed": .boolean(false)])
            ])])
        }
        let result = try await workspace.rpc("model.options", ["profile": .string("default")])
        #expect(result?.object?["model"] == .string("vendor/model"))
        let provider = result?.object?["providers"]?.array?.first?.object
        #expect(provider?["is_current"] == .boolean(true))
        #expect(provider?["unavailable_models"] == .array([.string("restricted")]))
        let confirm = try await workspace.rpc("profiles.configure", [
            "name": .string("default"), "provider": .string("router"), "model": .string("vendor/model")
        ])
        #expect(confirm?.object?["confirm_required"] == .boolean(true))
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            try await workspace.rpc("profiles.configure", [
                "name": .string("default"), "provider": .string("router"), "model": .string("restricted"),
                "confirm_expensive_model": .boolean(true)
            ])
        }
    }

    @Test func selectsFirstPrimaryModelWithoutReadingOrChangingDisplaySettings() async throws {
        var model: String?
        let workspace = OpenClawWorkspace { method, params in
            switch method {
            case "agents.list":
                var agent: Object = ["id": .string("studio"), "name": .string("Studio")]
                if let model { agent["model"] = .object(["primary": .string(model)]) }
                return .object(["defaultId": .string("studio"), "agents": .array([.object(agent)])])
            case "models.list":
                #expect(params["agentId"] == .string("studio"))
                return .object(["models": .array([.object(["id": .string("vendor/model"),
                    "provider": .string("router"), "available": .boolean(true)])])])
            case "agents.update":
                #expect(params == ["agentId": .string("studio"), "model": .string("router/vendor/model")])
                model = params["model"]?.string
                return .object(["ok": .boolean(true), "agentId": .string("studio")])
            default:
                throw WorkspaceClientError.invalidRequest
            }
        }
        workspace.sharedAvailable = true
        let agent: Object = ["name": .string("default")]
        let current = try await workspace.rpc("profiles.describe", agent)
        #expect(current?.object?["model"]?.object?["default"] == .string(""))
        var change = agent
        change["provider"] = .string("router")
        change["model"] = .string("vendor/model")
        let warning = try await workspace.rpc("profiles.configure", change)
        #expect(warning?.object?["confirm_required"] == .boolean(true))
        #expect(model == nil)
        change["confirm_expensive_model"] = .boolean(true)
        let result = try await workspace.rpc("profiles.configure", change)
        #expect(result?.object?["applied"]?.object?["model"] == .boolean(true))
        let selected = try await workspace.rpc("profiles.describe", agent)
        #expect(selected?.object?["model"] == .object(["provider": .string("router"), "default": .string("vendor/model")]))
    }

    @Test func readsConfinedWorkspaceAndRefusesTraversal() async throws {
        var reads = 0
        let workspace = OpenClawWorkspace { method, params in
            if method == "agents.list" { return directory }
            #expect(method == "agents.workspace.get")
            #expect(params["path"] == .string("one/notes.md"))
            #expect(params["agentId"] == .string("studio"))
            reads += 1
            return .object(["agentId": .string("studio"), "file": .object([
                "name": .string("notes.md"), "size": .integer(4), "path": .string("one/notes.md"),
                "encoding": .string("utf8"), "mimeType": .string("text/plain"), "content": .string("read")
            ])])
        }
        let result = try await workspace.http(.init(path: "/api/files/read", method: .get,
            query: [.init(name: "path", value: "/srv/studio/one/notes.md")]))
        #expect(result?.object?["locked_root"] == .string("/srv/studio"))
        #expect(result?.object?["data_url"] == .string("data:text/plain;base64,cmVhZA=="))
        for path in ["/srv/studio/../one", "/srv/studio-alt/one", "/srv/studio/sub\\file", "/a"] {
            await #expect(throws: WorkspaceClientError.invalidRequest) {
                try await workspace.http(.init(path: "/api/files/read", method: .get,
                    query: [.init(name: "path", value: path)]))
            }
        }
        #expect(reads == 1)
    }

    @Test func mcpInventoryNeverIncludesConnectionDetails() async throws {
        let workspace = OpenClawWorkspace { method, _ in
            #expect(method == "config.get")
            return .object(["config": .object(["mcp": .object(["servers": .object([
                "issues": .object(["url": .string("https://example.test/?key=secret"),
                    "headers": .object(["Authorization": .string("secret")])])
            ])])])])
        }
        let result = try await workspace.rpc("mcp.servers.list", [:])
        #expect(result == .object(["source": .string("openclaw"), "servers": .array([.object(["name": .string("issues"),
            "transport": .string("sse"), "enabled": .boolean(true), "args": .array([])])])]))
    }

    @Test func scheduleMutationChecksAgentAndUsesConfigRevision() async throws {
        var job: Object = ["id": .string("daily"), "name": .string("News"), "configRevision": .string("r1"),
            "agentId": .string("studio"), "sessionTarget": .string("isolated"), "enabled": .boolean(true),
            "schedule": .object(["kind": .string("every"), "everyMs": .integer(3600000)]),
            "delivery": .object(["mode": .string("none")]),
            "payload": .object(["kind": .string("agentTurn"), "message": .string("Summarize")])]
        var writes = 0
        let workspace = OpenClawWorkspace { method, params in
            switch method {
            case "agents.list": return directory
            case "cron.get": return .object(job)
            default:
                #expect(method == "cron.update")
                #expect(params == ["id": .string("daily"), "expectedConfigRevision": .string("r1"),
                    "patch": .object(["enabled": .boolean(false)])])
                writes += 1
                job["enabled"] = .boolean(false)
                return .object(job)
            }
        }
        let path = "/api/cron/jobs/daily/pause"
        await #expect(throws: WorkspaceClientError.rejected(code: "not_found")) {
            try await workspace.http(.init(path: path, method: .post, query: [.init(name: "profile", value: "main")]))
        }
        let result = try await workspace.http(.init(path: path, method: .post, query: [.init(name: "profile", value: "default"), .init(name: "expected_revision", value: "r1")]))
        #expect(result?.object?["enabled"] == .boolean(false))
        #expect(result?.object?["schedule"]?.object?["minutes"] == .integer(60))
        #expect(writes == 1)
    }

    @Test func cronHistoryUsesExactRunBindingForSelectedAgent() async throws {
        let key = "agent:studio:cron:daily:run:123"
        let workspace = OpenClawWorkspace { method, params in
            switch method {
            case "agents.list": return directory
            case "cron.get":
                return .object(["id": .string("daily"), "agentId": .string("studio"), "sessionTarget": .string("isolated")])
            case "cron.runs":
                let run: Object = ["jobId": .string("daily"), "runId": .string("run:123"), "ts": .integer(1777777777000),
                    "sessionKey": .string(key), "sessionId": .string("123")]
                var other = run
                other["sessionKey"] = .string("agent:main:cron:daily:run:123")
                return .object(["entries": .array([.object(other), .object(run)])])
            default:
                #expect(method == "cron.history")
                #expect(params == ["id": .string("daily"), "runId": .string("run:123"), "limit": .integer(200)])
                return .object(["messages": .array([]), "nextCursor": .string("older")])
            }
        }
        let result = try await workspace.http(.init(path: "/api/cron/jobs/daily/runs", method: .get))
        let runs = try #require(result?.object?["runs"]?.array)
        #expect(runs.count == 1)
        let id = try #require(runs.first?.object?["id"]?.string)
        #expect(workspace.scheduledRun(sessionID: id, profile: "main") == nil)
        let run = try #require(workspace.scheduledRun(sessionID: id, profile: "default"))
        #expect(run.key == key)
        let page = try await workspace.scheduledHistory(sessionID: id, profile: "default", key: key, cursor: nil)
        #expect(page?["olderCursor"] == .string("older"))
        #expect(page?["sessionId"] == .string(id))
    }

    @Test func scheduleCreationRetainsMatchingIntervalAndUsesLocalDelivery() async throws {
        let workspace = OpenClawWorkspace { method, params in
            if method == "agents.list" { return directory }
            #expect(method == "cron.add")
            #expect(params["agentId"] == .string("studio"))
            #expect(params["sessionTarget"] == .string("isolated"))
            #expect(params["delivery"]?.object?["mode"] == .string("none"))
            #expect(params["schedule"]?.object?["everyMs"] == .integer(3_600_000))
            var row = params
            row["id"] = .string("hourly")
            row["enabled"] = .boolean(true)
            return .object(row)
        }
        let result = try await workspace.http(.init(path: "/api/cron/jobs", method: .post,
            body: ["name": .string("Status"), "prompt": .string("Check status"),
                "schedule": .string("every 1h"), "deliver": .string("local")]))
        #expect(result?.object?["schedule"] == .string("every 1h"))
    }

    @Test func logSearchUsesRedactedStructuredTailAndKeepsQueryLocal() async throws {
        let workspace = OpenClawWorkspace { method, params in
            #expect(method == "logs.tail")
            #expect(params == ["limit": .integer(500), "maxBytes": .integer(524288)])
            let row: Object = ["time": .string("2026-12-27T08:53:57.123+00:00"),
                "message": .string("Retry Authorization: Bearer personal-credential"),
                "_meta": .object(["name": .string(#"{"subsystem":"gateway/ws"}"#), "logLevelName": .string("WARN")]),
                "hostname": .string("private-host")]
            let line = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
            return .object(["lines": .array([.string("raw log"), .string(line)])])
        }
        let reply = try await workspace.http(.init(path: "/api/logs", method: .get, query: [
            .init(name: "file", value: "gateway"), .init(name: "search", value: "retry"),
            .init(name: "level", value: "WARNING")
        ]))
        let lines = try #require(reply?.object?["lines"]?.array)
        #expect(lines.count == 1)
        let line = try #require(lines.first?.string)
        #expect(line.contains("WARNING gateway/ws: Retry"))
        #expect(!line.contains("personal-credential"))
        #expect(!line.contains("private-host"))
    }

    @Test func openClawCatalogAndHubRespectAgentFiltersWithoutGlobalMutations() async throws {
        var reads = 0
        let workspace = OpenClawWorkspace { method, params in
            if method == "agents.list" { return directory }
            #expect(params["agentId"] == .string("studio"))
            if method == "skills.status" {
                let allowed: JSON = .object(["name": .string("weather"), "source": .string("openclaw-bundled"),
                    "eligible": .boolean(true), "filePath": .string("/skills/weather/SKILL.md")])
                let excluded: JSON = .object(["name": .string("private"), "blockedByAgentFilter": .boolean(true),
                    "eligible": .boolean(true), "filePath": .string("/skills/private/SKILL.md")])
                let unavailable: JSON = .object(["name": .string("calendar"), "eligible": .boolean(false)])
                return .object(["agentId": .string("studio"), "skills": .array([allowed, excluded, unavailable])])
            }
            #expect(method == "skills.files.get")
            #expect(params["path"] == .string("/skills/weather/SKILL.md"))
            reads += 1
            return .object(["name": .string("weather"), "path": .string("/skills/weather/SKILL.md"),
                "content": .string("Read the forecast.")])
        }
        let list = try await workspace.http(.init(path: "/api/skills", method: .get))
        #expect(list?.array?.compactMap { $0.object?["name"]?.string } == ["weather", "calendar"])
        #expect(list?.array?.last?.object?["enabled"] == .boolean(false))
        #expect(list?.array?.first?.object?["provenance"] == .string("openclaw-bundled"))
        let sources = try await workspace.http(.init(path: "/api/skills/hub/sources", method: .get))
        #expect(sources?.object?["installed"] == .array([.string("weather"), .string("calendar")]))
        let search = try await workspace.http(.init(path: "/api/skills/hub/search", method: .get,
            query: [.init(name: "q", value: "WEATH")]))
        #expect(search?.object?["results"]?.array?.count == 1)
        let preview = try await workspace.http(.init(path: "/api/skills/hub/preview", method: .get,
            query: [.init(name: "identifier", value: "weather")]))
        #expect(preview?.object?["skill_md"] == .string("Read the forecast."))
        await #expect(throws: WorkspaceClientError.invalidRequest) {
            try await workspace.http(.init(path: "/api/skills/content", method: .get,
                query: [.init(name: "name", value: "private")]))
        }
        let toggle = try await workspace.http(.init(path: "/api/skills/toggle", method: .put,
            body: ["name": .string("weather"), "profile": .string("default"), "enabled": .boolean(false)]))
        #expect(toggle == nil)
        #expect(reads == 1)
    }

    @Test func mismatchedInstalledSkillDocumentIsRejected() async throws {
        let workspace = OpenClawWorkspace { method, _ in
            if method == "agents.list" { return directory }
            if method == "skills.status" {
                return .object(["agentId": .string("studio"), "skills": .array([
                    .object(["name": .string("daily"), "filePath": .string("/studio/SKILL.md")])])])
            }
            return .object(["name": .string("daily"), "path": .string("/another/SKILL.md"), "content": .string("wrong")])
        }
        await #expect(throws: WorkspaceClientError.invalidResponse) {
            try await workspace.http(.init(path: "/api/skills/content", method: .get,
                query: [.init(name: "name", value: "daily")]))
        }
    }

    @Test func messagingStatesReflectAccountHealthWithoutProbing() async throws {
        let workspace = OpenClawWorkspace { method, params in
            #expect(method == "channels.status")
            #expect(params == ["probe": .boolean(false)])
            return .object(["channels": .object(["a": .object([:]), "b": .object(["configured": .boolean(true)]),
                "c": .object([:])]), "channelAccounts": .object([
                    "a": .array([.object(["running": .boolean(true)])])
                ])])
        }
        let result = try await workspace.http(.init(path: "/api/messaging/platforms", method: .get))
        let rows = try #require(result?.object?["platforms"]?.array)
        #expect(rows.compactMap { $0.object?["state"]?.string } == ["running", "configured", "disabled"])
    }
}
