import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawProjectTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    @MainActor
    private final class Fixture {
        var session: Object = ["key": .string("agent:main:bighelp:one"), "sessionId": .string("one"),
            "projectId": .string("fixture"), "kind": .string("direct"), "agentId": .string("main"),
            "totalTokens": .integer(42)]
        var artifact: Object = ["id": .string("picture"), "title": .string("image.png"),
            "mimeType": .string("image/png"), "sizeBytes": .integer(1), "sessionKey": .string("agent:main:bighelp:one"),
            "download": .object(["mode": .string("bytes")])]
        var otherProjects: [JSON] = []
        var project: Object?
        var writes: [String] = []
        var staleRead = false

        func gateway(admin: Bool = true) throws -> OpenClawGateway {
            let gateway = OpenClawGateway(scope: "test") { [self] method, params in
                switch method {
                case "agents.list":
                    return .object(["defaultId": .string("main"), "agents": .array([.object(["id": .string("main")])])])
                case "projects.list":
                    return .object(["projects": .array((project.map { [.object($0)] } ?? []) + otherProjects)])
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
                    return .object(["sessions": .array([.object(session)])])
                case "sessions.describe":
                    #expect(params["key"] == session["key"])
                    return .object(["session": .object(session)])
                case "sessions.diff":
                    #expect(params["sessionKey"] == session["key"])
                    #expect(params["scope"] == .string("uncommitted"))
                    return .object(["sessionKey": .string("agent:main:bighelp:one"), "root": .string("/srv/fixture"),
                        "branch": .string("main"), "additions": .integer(1), "deletions": .integer(0),
                        "files": .array([.object(["path": .string("f"), "status": .string("added"),
                            "additions": .integer(1), "deletions": .integer(0), "patch": .string("+line")])])])
                case "projects.moveSessionOptions":
                    return .object(["available": .boolean(true), "projects": .array([.object(["id": .string("fixture")])])])
                case "projects.moveSession":
                    writes.append(method)
                    #expect(params["sessionKey"] == session["key"])
                    #expect(params["projectId"] == .string("fixture"))
                    session["projectId"] = params["projectId"]
                    session["workspaceDir"] = .string("/srv/worktrees/test")
                    session["worktree"] = .object(["branch": .string("test"), "repoRoot": .string("/srv/fixture")])
                    return .object(["status": .string("moved"), "projectId": .string("fixture"), "branch": .string("test")])
                case "artifacts.list":
                    #expect(params["messageRole"] == .string("assistant"))
                    return .object(["artifacts": .array([.object(artifact)])])
                case "artifacts.download":
                    #expect(params["artifactId"] == .string("picture"))
                    #expect(params["messageRole"] == .string("assistant"))
                    return .object(["artifact": .object(artifact), "encoding": .string("base64"), "data": .string("YQ==")])
                default: throw DirectHermesError.invalidResponse
                }
            }
            let methods = ["agents.list", "sessions.list", "chat.history", "projects.register", "projects.rename", "projects.list",
                "projects.moveSession", "projects.moveSessionOptions", "sessions.describe", "sessions.diff",
                "artifacts.list", "artifacts.download"]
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

    @Test func archiveIsReversibleAndBoundToRegistration() async throws {
        let fixture = Fixture()
        let gateway = try fixture.gateway()
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        gateway.projectState.defaults = defaults
        var request = create()
        request["description"] = .string("Fixture notes")
        let created = try await gateway.projectRPC("projects.create", request)
        #expect(created.object?["project"]?.object?["description"] == .string("Fixture notes"))
        let archive: Object = ["id": .string("fixture"), "restore": .boolean(false)]
        let archived = try await gateway.projectRPC("projects.archive", archive)
        #expect(archived.object?["active_id"] == .null)
        #expect(archived.object?["projects"]?.array?.first?.object?["archived"] == .boolean(true))
        let next = try fixture.gateway()
        next.projectState.defaults = defaults
        let id: Object = ["id": .string("fixture")]
        let reloaded = try await next.projectRPC("projects.get", id)
        #expect(reloaded.object?["project"]?.object?["archived"] == .boolean(true))
        next.projectState.scope = "another computer"
        let other = try await next.projectRPC("projects.get", id)
        #expect(other.object?["project"]?.object?["archived"] == .boolean(false))
        #expect(other.object?["project"]?.object?["description"] == nil)
        let restored = try await gateway.projectRPC("projects.archive", ["id": .string("fixture"), "restore": .boolean(true)])
        #expect(restored.object?["projects"]?.array?.first?.object?["archived"] == .boolean(false))
        #expect(fixture.writes == ["projects.register"])
    }

    @Test func verifiesManagedWorktreeAfterMovingAGeneralChat() async throws {
        let fixture = Fixture()
        let gateway = try fixture.gateway()
        _ = try await gateway.projectRPC("projects.create", create())
        fixture.session["projectId"] = nil
        let request: Object = ["session_key": .string("one"), "cwd": .string("/srv/fixture")]
        let result = try await gateway.projectRPC("session.workspace.move", request)
        #expect(result.object?["cwd"] == .string("/srv/worktrees/test"))
        #expect(result.object?["project_id"] == .string("fixture"))
        let found = try await gateway.projectRPC("projects.for_cwd", ["cwd": .string("/srv/worktrees/test")])
        #expect(found.object?["project"]?.object?["id"] == .string("fixture"))
        let tree = try await gateway.projectRPC("projects.tree", [:])
        let repo = tree.object?["projects"]?.array?.first?.object?["repos"]?.array?.first?.object
        #expect(repo?["groups"]?.array?.first?.object?["path"] == .string("/srv/worktrees/test"))
        await #expect(throws: WorkspaceClientError.self) {
            _ = try await gateway.projectRPC("session.workspace.move", request)
        }
        #expect(fixture.writes == ["projects.register", "projects.moveSession"])
    }

    @Test func groupedFoldersRequireLiveRegistrationsAndCannotRemoveThePhysicalCheckout() async throws {
        let fixture = Fixture()
        let gateway = try fixture.gateway()
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        gateway.projectState.defaults = defaults
        _ = try await gateway.projectRPC("projects.create", create())
        let id: Object = ["id": .string("fixture")]
        let extra: Object = ["id": .string("fixture"), "path": .string("/srv/extra")]
        let add: Object = ["id": .string("fixture"), "path": .string("/srv/extra"),
                           "is_primary": .boolean(true), "label": .string("App")]
        await #expect(throws: WorkspaceClientError.self) { _ = try await gateway.projectRPC("projects.add_folder", add) }
        fixture.otherProjects = [.object(["id": .string("extra"), "repoRoot": .string("/srv/extra"),
                                          "displayName": .string("Extra")])]
        let added = try await gateway.projectRPC("projects.add_folder", add)
        let folders = added.object?["project"]?.object?["folders"]?.array
        #expect(folders?.count == 2)
        #expect(folders?.last?.object?["is_primary"] == .boolean(true))
        #expect(folders?.last?.object?["label"] == .string("App"))
        let original: Object = ["id": .string("fixture"), "path": .string("/srv/fixture")]
        _ = try await gateway.projectRPC("projects.set_primary", original)
        let reloaded = try await gateway.projectRPC("projects.get", id)
        #expect(reloaded.object?["project"]?.object?["folders"]?.array?.first?.object?["is_primary"] == .boolean(true))
        await #expect(throws: WorkspaceClientError.self) {
            _ = try await gateway.projectRPC("projects.remove_folder", original)
        }
        _ = try await gateway.projectRPC("projects.remove_folder", extra)
        let removed = try await gateway.projectRPC("projects.get", id)
        #expect(removed.object?["project"]?.object?["folders"]?.array?.count == 1)
        _ = try await gateway.projectRPC("projects.add_folder", add)
        fixture.otherProjects = []
        let unregistered = try await gateway.projectRPC("projects.get", id)
        #expect(unregistered.object?["project"]?.object?["folders"]?.array?.count == 1)
        #expect(fixture.writes == ["projects.register"])
    }

    @Test func nativeChangesAreReadOnlyAndBoundToTheSession() async throws {
        let fixture = Fixture()
        let gateway = try fixture.gateway()
        _ = try await gateway.projectRPC("projects.create", create())
        fixture.session["workspaceDir"] = .string("/srv/fixture")
        let result = try await gateway.projectGit(profile: "default", id: "fixture", root: "/srv/fixture",
                                                  branch: false, index: { _ in nil })
        #expect(result.token == nil)
        #expect(result.status.object?["changed"] == .integer(1))
        #expect(result.patches["f"] == "+line")
        await #expect(throws: WorkspaceClientError.self) {
            _ = try await gateway.projectGit(profile: "default", id: "fixture", root: "/srv/another", branch: false) { _ in
                Issue.record("Unregistered checkout reached the companion")
                return nil
            }
        }
    }

    @Test func assistantArtifactsAreFetchedFromTheCurrentPhysicalChat() async throws {
        let fixture = Fixture()
        let gateway = try fixture.gateway()
        let session = try gateway.remember(fixture.session, profile: "default")
        let message: Object = ["content": .array([.object(["type": .string("image"), "artifactId": .string("picture")])])]
        let text = gateway.artifactText("Answer", message: message, session: session, sequence: 1)
        #expect(text.hasPrefix("Answer\nMEDIA:openclaw/"))
        let request: Object = ["agentId": .string("default"), "storedId": .string("one"),
            "items": .array([.object(["itemId": .string("turn"), "text": .string(text)])])]
        let result = try await gateway.artifactRPC("attachments.resolve", request)
        let row = result?["items"]?.array?.first?.object
        #expect(row?["text"] == .string("Answer"))
        let file = try #require(row?["attachments"]?.array?.first?.object)
        let id = try #require(file["id"])
        #expect(file["fileName"] == .string("image.png"))
        let fetch: Object = ["agentId": .string("default"), "attachmentId": id, "offset": .integer(0)]
        let chunk = try await gateway.artifactRPC("attachments.fetch", fetch)
        #expect(chunk?["data"] == .string("YQ=="))
        #expect(chunk?["nextOffset"] == .null)
        var other = fetch
        other["agentId"] = .string("other")
        await #expect(throws: WorkspaceClientError.self) { _ = try await gateway.artifactRPC("attachments.fetch", other) }
        fixture.session["sessionId"] = .string("replacement")
        await #expect(throws: DirectHermesError.self) { _ = try await gateway.artifactRPC("attachments.fetch", fetch) }
    }

    @Test func rejectsForeignDownloadTicketsAndMismatchedArtifacts() {
        let key = "agent:main:bighelp:one"
        let id = UUID().uuidString
        let managed = "/api/chat/media/outgoing/agent%3Amain%3Abighelp%3Aone/\(id)/full?mediaTicket=socket%2Fticket"
        let artifact = "artifact_managed_image_" + id
        #expect(OpenClawProjectArtifacts.validate(managed, key: key, artifact: artifact))
        #expect(!OpenClawProjectArtifacts.validate(managed, key: key, artifact: "different"))
        #expect(!OpenClawProjectArtifacts.validate(managed, key: "another", artifact: artifact))
        #expect(OpenClawProjectArtifacts.validate("/api/artifacts/download/socket/ticket", key: key, artifact: artifact))
        for url in ["https://foreign.invalid" + managed, "//foreign.invalid" + managed,
                    "/api/artifacts/download/../secret", "/api/artifacts/download/%2e%2e/token", managed + "&more=1"] {
            #expect(!OpenClawProjectArtifacts.validate(url, key: key, artifact: artifact))
        }
    }
}
