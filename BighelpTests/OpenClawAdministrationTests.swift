import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawAdministrationTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    @MainActor
    final class Fixture {
        var calls: [(String, Object)] = []
        var current = true
        var hash = "v1"
        var partial = false
        var wrongMemoryAgent = false
        var host: Object = ["skills": .object(["install": .object(["allowUploadedArchives": .boolean(true)])]), "agents": .object(["entries": .object(["writer": .object([:])])])]
        var savedKey = false
        var wrongReceipt = false
        var wrongDigest = false
        var uploadBytes = 0
        var installed = false
        var loseOwnerDuringUpload = false

        func client(admin: Bool = true) throws -> OpenClawAdministration {
            let gateway = OpenClawGateway(scope: "fixture") { [self] method, input in
                calls.append((method, input))
                return try reply(method, input)
            }
            let methods = ["agents.list", "sessions.list", "chat.history", "config.get", "config.patch",
                "memory.search", "memory.get", "memory.status", "models.list",
                "models.authStatus", "models.authSetApiKey", "models.authLogout", "skills.status",
                "skills.upload.begin", "skills.upload.chunk", "skills.upload.commit", "skills.install"]
            let scopes = admin ? ["operator.admin"] : ["operator.read"]
            _ = try gateway.receive(.object([
                "type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
                "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                    "auth": .object(["role": .string("operator"), "scopes": .array(scopes.map(JSON.string))]),
                    "features": .object(["methods": .array(methods.map(JSON.string))])])]))
            return OpenClawAdministration(gateway: gateway, profile: "writer") { self.current }
        }

        func reply(_ method: String, _ params: Object) throws -> JSON {
            switch method {
            case "agents.list":
                return .object(["defaultId": .string("main"), "agents": .array([
                    .object(["id": .string("main")]),
                    .object(["id": .string("writer"), "workspace": .string("/work")])])])
            case "memory.status":
                return .object(["agentId": .string("writer"), "providerId": .string("memory-core")])
            case "memory.search":
                return .object(["agentId": .string("writer"), "results": .array([
                    .object(["path": .string("MEMORY.md"), "snippet": .string("example"), "source": .string("memory")]),
                    .object(["path": .string("memory/../private.md"), "snippet": .string("unsafe"), "source": .string("memory")]),
                    .object(["snippet": .string("hidden"), "source": .string("sessions")])
                ])])
            case "memory.get":
                return .object(["agentId": .string(wrongMemoryAgent ? "main" : "writer"),
                    "providerId": .string("memory-core"), "status": .string("ok"),
                    "reference": params["reference"] ?? .null, "text": .string("example")])
            case "models.list":
                return .object(["models": .array(["current", "helper", "disabled"].map {
                    .object(["id": .string($0), "provider": .string("host"),
                        "manualSelectionAllowed": .boolean($0 != "disabled"), "supportsFastMode": .boolean(true)])
                })])
            case "config.get":
                return .object(["config": .object(host), "sourceConfig": .object(host), "valid": .boolean(true),
                    "hash": .string(hash), "configRevisionHash": .string("revision"), "appliedConfigHash": .string(partial ? "pending" : "revision")])
            case "config.patch":
                let raw = try #require(params["raw"]?.string)
                let delta = try JSONDecoder().decode(Object.self, from: Data(raw.utf8))
                func merge(_ old: Object, _ update: Object) -> Object {
                    var answer = old
                    for (key, row) in update {
                        if let changes = row.object { answer[key] = .object(merge(answer[key]?.object ?? [:], changes)) }
                        else { answer[key] = row == .null ? nil : row }
                    }
                    return answer
                }
                host = merge(host, delta)
                hash = "v2"
                return .object(["ok": .boolean(true), "hash": .string(hash)])
            case "models.authStatus":
                var profiles: [JSON] = []
                if savedKey {
                    profiles.append(.object(["profileId": .string("test:bighelp"), "type": .string("api_key"),
                        "logoutSupported": .boolean(true), "source": .string("saved")]))
                }
                return .object(["providerCapabilities": .array([.object(["provider": .string("test"), "apiKeySupported": .boolean(true)])]),
                    "providers": .array([.object(["provider": .string("test"), "status": .string(savedKey ? "static" : "missing"),
                        "apiKey": .object(["source": .string("private")]), "profiles": .array(profiles)])])])
            case "models.authSetApiKey":
                savedKey = true
                return .object(["provider": .string("test"), "profileId": .string(wrongReceipt ? "other" : "test:bighelp")])
            case "models.authLogout":
                savedKey = false
                return .object(["provider": .string("test"), "removedProfiles": .array([.string("test:bighelp")])])
            case "skills.status":
                let allowed = host["agents"]?.object?["entries"]?.object?["writer"]?.object?["skills"]
                let names = installed ? ["weather", "helper"] : ["weather"]
                var payload: Object = ["agentId": .string("writer"), "workspaceDir": .string("/work"),
                    "skills": .array(names.map {
                        .object(["name": .string($0), "baseDir": .string("/work/skills/" + $0),
                            "filePath": .string("/work/skills/" + $0 + "/SKILL.md"),
                            "blockedByAgentFilter": .boolean(allowed?.array?.contains(.string($0)) == false)])
                    })]
                payload["agentSkillFilter"] = allowed
                return .object(payload)
            case "skills.upload.begin":
                return .object(["uploadId": .string("upload"), "receivedBytes": .integer(0)])
            case "skills.upload.chunk":
                let bytes = try #require(Data(base64Encoded: params["dataBase64"]?.string ?? ""))
                uploadBytes += bytes.count
                if loseOwnerDuringUpload { current = false }
                return .object(["uploadId": .string("upload"), "receivedBytes": .integer(uploadBytes)])
            case "skills.upload.commit":
                return .object(["uploadId": .string("upload"), "receivedBytes": .integer(uploadBytes),
                    "sha256": wrongDigest ? .string("other") : params["sha256"] ?? .null])
            case "skills.install":
                installed = true
                return .object(["ok": .boolean(true), "slug": .string("helper"), "sha256": params["sha256"] ?? .null,
                    "targetDir": .string("/work/skills/helper")])
            default: throw WorkspaceClientError.invalidRequest
            }
        }
    }

    @Test func memorySearchUsesProviderReferencesAndRejectsCrossAgentReads() async throws {
        let fixture = Fixture()
        let client = try fixture.client(admin: false)
        let hits = try await client.searchMemory("example")
        #expect(hits.results.count == 2)
        let first = try #require(hits.results.first)
        #expect(hits.results.last?.canRead == false)
        #expect(try await client.previewMemory(first) == "example")
        let request = try #require(fixture.calls.last?.1)
        #expect(request["agentId"] == .string("writer"))
        #expect(request["reference"] == .object(["id": .string("MEMORY.md"), "providerId": .string("memory-core")]))
        fixture.wrongMemoryAgent = true
        await #expect(throws: WorkspaceClientError.invalidResponse) { try await client.previewMemory(first) }
        fixture.current = false
        await #expect(throws: WorkspaceClientError.ownerChanged) { try await client.previewMemory(first) }
    }

    @Test func runtimeEditsRetainFailoverAndRejectDisabledModels() async throws {
        let fixture = Fixture()
        let fallbacks: JSON = .array([.string("host/backup")])
        fixture.host["agents"] = .object(["entries": .object([
            "writer": .object(["model": .object(["fallbacks": fallbacks])])
        ])])
        let service = try fixture.client()
        let current = try await service.settings()
        var next = current.runtime
        next.model = "host/disabled"
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            try await service.changeRuntime(next, from: current)
        }
        #expect(!fixture.calls.contains { $0.0 == "config.patch" })
        next.model = "host/current"
        next.speed = "fast"
        next.childModel = "host/helper"
        next.childThinking = "medium"
        next.thinking = "off"
        try await service.changeRuntime(next, from: current)
        let writer = try #require(fixture.host["agents"]?.object?["entries"]?.object?["writer"]?.object)
        #expect(writer["model"]?.object?["fallbacks"] == fallbacks)
        #expect(writer["model"]?.object?["primary"] == .string("host/current"))
        #expect(writer["fastModeDefault"] == .boolean(true))
        #expect(writer["subagents"]?.object?["model"]?.object?["primary"] == .string("host/helper"))
        let updated = try await service.settings()
        next.childModel = nil
        next.childThinking = nil
        try await service.changeRuntime(next, from: updated)
        #expect(try await service.settings().runtime == next)
    }

    @Test func editorDiffsAuthoredValuesAndNeverResubmitsProtectedFields() async throws {
        let fixture = Fixture()
        fixture.host["mcp"] = .object(["servers": .object([
            "existing": .object(["enabled": .boolean(false), "url": .string("https://example.invalid/mcp"),
                "headers": .object(["Authorization": .string("Bearer private")])])
        ])])
        fixture.host["hooks"] = .object(["token": .string("sensitive"), "enabled": .boolean(true)])
        let client = try fixture.client()
        let full = try await client.document(.gateway)
        #expect(!full.text.contains("sensitive"))
        #expect(!full.text.contains("private"))
        let doc = try await client.document(.servers)
        let text = doc.text.replacingOccurrences(of: "false", with: "true")
        let edit = try client.review(doc, text: text)
        #expect(edit.paths == ["mcp.servers.existing.enabled"])
        #expect(throws: WorkspaceClientError.unavailable(.policyRestricted)) {
            try client.review(doc, text: text.replacingOccurrences(of: "__OPENCLAW_REDACTED__", with: "overwrite"))
        }
        try await client.save(edit)
        let patch = try #require(fixture.calls.first { $0.0 == "config.patch" }?.1["raw"]?.string)
        #expect(!patch.contains("headers"))
        #expect(!patch.contains("url"))
        #expect(!patch.contains("token"))
        await #expect(throws: WorkspaceClientError.conflict) { try await client.save(edit) }
    }

    @Test func removingAnMCPServerWithCredentialsRequiresASeparateDestructiveReview() async throws {
        let fixture = Fixture()
        fixture.host["mcp"] = .object(["servers": .object([
            "demo": .object(["args": .array([.string("private")]), "env": .object(["KEY": .string("hidden")])])
        ])])
        let client = try fixture.client()
        let full = try await client.document(.gateway)
        #expect(throws: WorkspaceClientError.unavailable(.policyRestricted)) {
            try client.review(full, text: "{}")
        }
        let doc = try await client.document(.servers)
        #expect(!doc.text.contains("private"))
        #expect(!doc.text.contains("hidden"))
        let replacing = try client.review(doc, text: #"{"demo":{"args":["--help"],"env":"__OPENCLAW_REDACTED__"}}"#)
        #expect(replacing.removesProtectedSettings)
        #expect(replacing.paths == ["mcp.servers.demo.args"])
        let removing = try client.review(doc, text: "{}")
        #expect(removing.removesProtectedSettings)
        try await client.save(removing)
        let patch = try #require(fixture.calls.first { $0.0 == "config.patch" }?.1["raw"]?.string)
        let delta = try JSONDecoder().decode(JSON.self, from: Data(patch.utf8))
        #expect(delta.object?["mcp"]?.object?["servers"]?.object?["demo"] == .null)
    }

    @Test func configurationUsesSummaryAndRejectsUnappliedOrUnsupportedValues() async throws {
        let fixture = Fixture()
        let client = try fixture.client()
        let state = try await client.settings()
        await #expect(throws: WorkspaceClientError.invalidRequest) {
            try await client.configure(settings: state, timeZone: "unknown/foo", timeout: 300, concurrency: 8, thinking: "low")
        }
        try await client.configure(settings: state, timeZone: "UTC", timeout: 300, concurrency: 8, thinking: "low")
        let patch = try #require(fixture.calls.first { $0.0 == "config.patch" }?.1)
        #expect(patch["response"] == .string("summary"))
        #expect(patch["replacePaths"] == nil)
        #expect(fixture.host["agents"]?.object?["entries"]?.object?["writer"]?.object?["thinkingDefault"] == .string("low"))
        fixture.partial = true
        await #expect(throws: WorkspaceClientError.conflict) { try await client.settings() }
    }

    @Test func webhookChangesKeepOtherRoutesAndRejectReservedPaths() async throws {
        let fixture = Fixture()
        let custom: JSON = .object(["id": .string("outside"), "match": .object(["path": .string("other")])])
        fixture.host["hooks"] = .object(["mappings": .array([custom])])
        let client = try fixture.client()
        let state = try await client.settings()
        for invalid in ["../escape", "agent", "wake", "other"] {
            await #expect(throws: (any Error).self) {
                try await client.changeHook(invalid, remove: false, settings: state)
            }
        }
        #expect(!fixture.calls.contains { $0.0 == "config.patch" })
        try await client.changeHook("issue", remove: false, settings: state)
        let added = try await client.settings()
        #expect(added.managedRoutes == ["issue"])
        let payload = try #require(fixture.host["hooks"]?.object?["mappings"]?.array)
        #expect(payload.first == custom)
        #expect(payload.last?.object?["agentId"] == .string("writer"))
        #expect(payload.last?.object?["deliver"] == .boolean(false))
        try await client.changeHook("issue", remove: true, settings: added)
        #expect(fixture.host["hooks"]?.object?["mappings"] == .array([custom]))
    }

    @Test func operatorReadsNeverGrantAdministration() async throws {
        let fixture = Fixture()
        let client = try fixture.client(admin: false)
        #expect(client.capabilities.isEmpty)
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            try await client.saveKey(provider: "test", replacing: nil, key: "example")
        }
        #expect(fixture.calls.isEmpty)
    }

    @Test func skillsAreScopedToOneAgentAndRevision() async throws {
        let fixture = Fixture()
        let client = try fixture.client()
        let state = try await client.settings()
        let skills = try await client.skills(settings: state)
        try await client.setSkills([], settings: state, inventory: skills)
        let patch = try #require(fixture.calls.first { $0.0 == "config.patch" }?.1)
        #expect(patch["replacePaths"] == .array([.string("agents.entries.writer.skills")]))
        #expect(patch["baseHash"] == .string("v1"))
        #expect(!fixture.calls.contains { $0.0 == "skills.update" })
        #expect(fixture.host["agents"]?.object?["entries"]?.object?["writer"]?.object?["skills"] == .array([]))
        await #expect(throws: WorkspaceClientError.conflict) {
            try await client.setSkills(["weather"], settings: state, inventory: skills)
        }
        #expect(fixture.calls.filter { $0.0 == "config.patch" }.count == 1)
    }

    @Test func credentialsUseOnlyTheSelectedAgentAndExactKeyProfile() async throws {
        let fixture = Fixture()
        let client = try fixture.client()
        try await client.saveKey(provider: "test", replacing: nil, key: "fixture-key")
        let created = try #require(fixture.calls.first { $0.0 == "models.authSetApiKey" }?.1)
        #expect(created["agentId"] == .string("writer"))
        #expect(created["profileId"] == .string("test:bighelp"))
        await #expect(throws: WorkspaceClientError.conflict) {
            try await client.saveKey(provider: "test", replacing: nil, key: "duplicate")
        }
        try await client.removeKey(provider: "test", profileID: "test:bighelp")
        let removed = try #require(fixture.calls.first { $0.0 == "models.authLogout" }?.1)
        #expect(removed == ["provider": .string("test"), "agentId": .string("writer"),
                            "profileIds": .array([.string("test:bighelp")])])
        fixture.wrongReceipt = true
        await #expect(throws: WorkspaceClientError.outcomeUnknown) {
            try await client.saveKey(provider: "test", replacing: nil, key: "fixture-key")
        }
    }

    @Test func uploadValidatesDigestAndAgentAndStopsOnOwnerChange() async throws {
        let data = Data([80, 75, 3, 4]) + Data(repeating: 4, count: 275_000)
        let fixture = Fixture()
        let client = try fixture.client()
        try await client.installArchive(data, slug: "helper")
        #expect(fixture.uploadBytes == data.count)
        #expect(fixture.calls.filter { $0.0 == "skills.upload.chunk" }.count > 1)
        let install = try #require(fixture.calls.first { $0.0 == "skills.install" }?.1)
        #expect(install["agentId"] == .string("writer"))
        #expect(install["force"] == .boolean(false))
        for changed in [true, false] {
            let interrupted = Fixture()
            interrupted.loseOwnerDuringUpload = changed
            interrupted.wrongDigest = !changed
            let scoped = try interrupted.client()
            await #expect(throws: (any Error).self) {
                try await scoped.installArchive(data, slug: "helper")
            }
            #expect(!interrupted.calls.contains { $0.0 == "skills.install" })
        }
    }

    @Test func steeringOptInChangesOnlyTheReviewedGatewayField() async throws {
        let fixture = Fixture()
        let client = try fixture.client()
        let initial = try await client.settings()
        #expect(!initial.steeringEnabled)
        let agents = fixture.host["agents"]
        try await client.configure(settings: initial, timeZone: nil, timeout: nil, concurrency: nil,
                                   thinking: nil, steeringEnabled: true)
        #expect(fixture.host["agents"] == agents)
        #expect(try await client.settings().steeringEnabled)
        #expect(fixture.host["gateway"] == .object(["sessionControl": .object(["steeringEnabled": .boolean(true)])]))
        await #expect(throws: WorkspaceClientError.conflict) {
            try await client.configure(settings: initial, timeZone: nil, timeout: nil, concurrency: nil,
                                       thinking: nil, steeringEnabled: true)
        }
        #expect(fixture.calls.filter { $0.0 == "config.patch" }.count == 1)
    }
}
