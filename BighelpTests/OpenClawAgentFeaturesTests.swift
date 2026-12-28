import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawAgentFeaturesTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    @MainActor private final class Host {
        var documents = ["main/SOUL.md": "Keep these instructions.\n", "main/MEMORY.md": "remember"]
        var created = false
        var calls: [String] = []

        func call(_ method: String, _ params: Object) throws -> JSON {
            calls.append(method)
            if method == "agents.list" {
                let agents: [JSON] = (created ? ["main", "copy"] : ["main"]).map { .object(["id": .string($0)]) }
                return .object(["agents": .array(agents), "defaultId": .string("main")])
            }
            if method == "agents.create" {
                #expect(params["agentId"] == .string("copy"))
                #expect(params["onboarding"] == .boolean(false))
                #expect(params.count == 3)
                created = true
                return .object(["agentId": .string("copy"), "ok": .boolean(true), "workspace": .string("/copy")])
            }
            let agent = try #require(params["agentId"]?.string)
            let name = try #require(params["name"]?.string)
            let key = agent + "/" + name
            if method == "agents.files.set" {
                #expect(params["expectedWorkspace"] == .string("/" + agent))
                if let prior = documents[key] {
                    #expect(params["expectedHash"] == .string("version-" + prior))
                } else { #expect(params["expectedMissing"] == .boolean(true)) }
                documents[key] = params["content"]?.string
            } else { #expect(method == "agents.files.get") }
            var fields: Object = ["name": .string(name), "missing": .boolean(documents[key] == nil)]
            if let value = documents[key] {
                fields["content"] = .string(value)
                fields["hash"] = .string("version-" + value)
            }
            return .object(["agentId": .string(agent), "file": .object(fields), "ok": .boolean(true),
                            "workspace": .string("/" + agent)])
        }
    }

    @Test func copiesOnlyBootstrapFilesAndLeavesTheOriginalIntact() async throws {
        let host = Host()
        let workspace = OpenClawWorkspace { try host.call($0, $1) }
        let input: Object = ["name": .string("copy"), "clone_from": .string("default"),
                             "mirror_credentials": .boolean(false), "clone_all": .boolean(false)]
        let result = try await workspace.rpc("profiles.create", input)
        #expect(result?.object?["mirrored"]?.object?["auth"] == .boolean(false))
        #expect(host.documents["copy/SOUL.md"] == "Keep these instructions.\n")
        #expect(host.documents["copy/MEMORY.md"] == "remember")
        #expect(host.documents.count == 4)
        await #expect(throws: WorkspaceClientError.conflict) { try await workspace.rpc("profiles.create", input) }
        #expect(host.calls.filter { $0 == "agents.create" }.count == 1)
    }

    @Test func namedInstructionsRespectRoleVersionAndOriginalBytes() async throws {
        let host = Host()
        let workspace = OpenClawWorkspace { try host.call($0, $1) }
        let original = host.documents["main/SOUL.md"]
        let read: Object = ["profile": .string("default"), "action": .string("load")]
        let prompt: JSON = .object(["system_prompt": .string("Be brief.")])
        let save: Object = ["profile": .string("default"), "action": .string("save"),
            "config": .object(["agent": .object(["personalities": .object(["brief": prompt])])])]
        func activate(_ name: String) -> Object {
            ["profile": .string("default"), "action": .string("activate"), "name": .string(name),
             "config": .object(["display": .object(["personality": .string(name)])])]
        }
        _ = try await workspace.personalities(read, canEdit: false)
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            try await workspace.personalities(save, canEdit: false)
        }
        _ = try await workspace.personalities(save, canEdit: true)
        #expect(host.documents["main/SOUL.md"] == original)
        _ = try await workspace.personalities(read, canEdit: true)
        _ = try await workspace.personalities(activate("brief"), canEdit: true)
        #expect(host.documents["main/SOUL.md"]?.contains("Be brief.") == true)
        let active = try await workspace.personalities(read, canEdit: true)
        #expect(active["display"]?.object?["personality"] == .string("brief"))
        _ = try await workspace.personalities(activate(""), canEdit: true)
        #expect(host.documents["main/SOUL.md"] == original)
        _ = try await workspace.personalities(read, canEdit: true)
        host.documents["main/SOUL.md"] = "Changed remotely."
        await #expect(throws: WorkspaceClientError.conflict) {
            try await workspace.personalities(activate("brief"), canEdit: true)
        }
        #expect(host.documents["main/SOUL.md"] == "Changed remotely.")
    }
}

extension OpenClawAgentFeaturesTests {
    @Test func policyCopyDoesNotShareDirectoriesProvidersOrSandboxMounts() {
        let policy = OpenClawWorkspace.copyablePolicy([
            "workspace": .string("/private/workspace"),
            "model": .object(["primary": .string("fixture/demo"), "extra": .string("private")]),
            "tools": .object(["allow": .array([.string("read")]), "exec": .object(["pathPrepend": .string("/private")])]),
            "sandbox": .object(["mode": .string("all"), "scope": .string("shared"), "docker": .object(["binds": .array([.string("/private")])])]),
            "memorySearch": .object(["enabled": .boolean(true), "extraPaths": .array([.string("/private")])]),
            "params": .object(["extraHeaders": .object(["value": .string("private")])])
        ])
        #expect(policy["model"] == .object(["primary": .string("fixture/demo")]))
        #expect(policy["tools"] == .object(["allow": .array([.string("read")])]))
        #expect(policy["sandbox"] == .object(["mode": .string("all"), "scope": .string("agent")]))
        #expect(policy["memorySearch"] == .object(["enabled": .boolean(true)]))
        #expect(policy["workspace"] == nil)
        #expect(policy["params"] == nil)
    }
}
