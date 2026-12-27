import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawProjectTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    @MainActor
    private final class Fixture {
        var project: Object?
        var writes: [String] = []
        var staleRead = false

        func gateway(admin: Bool = true) throws -> OpenClawGateway {
            let gateway = OpenClawGateway(scope: "test") { [self] method, params in
                switch method {
                case "agents.list":
                    return .object(["defaultId": .string("main"), "agents": .array([.object(["id": .string("main")])])])
                case "projects.list":
                    return .object(["projects": .array(project.map { [.object($0)] } ?? [])])
                case "projects.register":
                    writes.append(method)
                    #expect(params == ["path": .string("/srv/fixture"), "name": .string("Example")])
                    let row: Object = ["id": .string("fixture"), "source": .string("registered"),
                        "displayName": .string("Example"), "repoRoot": .string("/srv/fixture")]
                    project = row
                    return .object(row)
                case "projects.rename":
                    writes.append(method)
                    #expect(params == ["projectId": .string("fixture"), "name": .string("Renamed")])
                    var row = try #require(project)
                    row["displayName"] = params["name"]
                    if !staleRead { project = row }
                    return .object(row)
                case "sessions.list":
                    return .object(["sessions": .array([.object(["key": .string("agent:main:bighelp:one"),
                        "sessionId": .string("one"), "projectId": .string("fixture"), "kind": .string("direct"),
                        "agentId": .string("main"), "totalTokens": .integer(42)])])])
                default: throw DirectHermesError.invalidResponse
                }
            }
            let methods = ["agents.list", "sessions.list", "chat.history", "projects.register", "projects.rename", "projects.list"]
            let scopes = admin ? ["operator.read", "operator.admin"] : ["operator.read"]
            let auth: Object = ["role": .string("operator"), "scopes": .array(scopes.map(JSON.string))]
            _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
                "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4), "auth": .object(auth),
                                    "features": .object(["methods": .array(methods.map(JSON.string))])])]))
            return gateway
        }
    }

    private func create(_ path: String = "/srv/fixture") -> Object {
        ["profile": .string("default"), "name": .string("Example"), "folders": .array([.string(path)]),
         "primary_path": .string(path), "use": .boolean(true)]
    }

    private var rename: Object { ["id": .string("fixture"), "name": .string("Renamed")] }

    @Test func verifiesRegistrationRenameAndConnectionScopedSelection() async throws {
        let fixture = Fixture()
        let gateway = try fixture.gateway()
        _ = try await gateway.projectRPC("projects.create", create())
        let list = try await gateway.projectRPC("projects.list", [:])
        #expect(list.object?["active_id"] == .string("fixture"))
        let updated = try await gateway.projectRPC("projects.update", rename)
        #expect(updated.object?["project"]?.object?["name"] == .string("Renamed"))
        let other = try fixture.gateway()
        let anotherList = try await other.projectRPC("projects.list", [:])
        #expect(anotherList.object?["active_id"] == .null)
        let selection = try await other.projectRPC("projects.set_active", ["id": .string("fixture")])
        #expect(selection.object?["active_id"] == .string("fixture"))
        let tree = try await gateway.projectRPC("projects.tree", [:])
        #expect(tree.object?["projects"]?.array?.first?.object?["totalTokens"] == .integer(42))
        fixture.project = nil
        let empty = try await gateway.projectRPC("projects.list", [:])
        #expect(empty.object?["active_id"] == .null)
        #expect(fixture.writes == ["projects.register", "projects.rename"])
    }

    @Test func rejectsUnsafeOrUnconfirmedChanges() async throws {
        let fixture = Fixture()
        let gateway = try fixture.gateway()
        let reader = try fixture.gateway(admin: false)
        await #expect(throws: WorkspaceClientError.self) { _ = try await reader.projectRPC("projects.create", create()) }
        for path in ["/", "https://example.org/repo", "/srv/../fixture", "//share/repo"] {
            await #expect(throws: WorkspaceClientError.self) { _ = try await gateway.projectRPC("projects.create", create(path)) }
        }
        _ = try await gateway.projectRPC("projects.create", create())
        fixture.staleRead = true
        do {
            _ = try await gateway.projectRPC("projects.update", rename)
            Issue.record("Unconfirmed rename reported success")
        } catch WorkspaceClientError.outcomeUnknown {}
        fixture.project?["source"] = .string("workspace")
        await #expect(throws: WorkspaceClientError.self) { _ = try await gateway.projectRPC("projects.update", rename) }
        fixture.project?["source"] = .string("registered")
        fixture.project?["agentId"] = .string("other")
        await #expect(throws: WorkspaceClientError.self) { _ = try await gateway.projectRPC("projects.update", rename) }
        #expect(fixture.writes == ["projects.register", "projects.rename"])
    }
}
