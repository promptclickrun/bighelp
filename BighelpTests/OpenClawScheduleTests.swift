import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawScheduleTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    @MainActor
    private final class Fixture {
        var job: Object = [:]
        var actions: [String] = []
        var allowed: [JSON] = []

        func workspace() -> OpenClawWorkspace {
            OpenClawWorkspace { [self] method, params in
                switch method {
                case "agents.list":
                    return .object(["defaultId": .string("main"), "agents": .array([.object(["id": .string("main")])])])
                case "models.list":
                    #expect(params["agentId"] == .string("main"))
                    #expect(params["view"] == .string("configured"))
                    return .object(["models": .array([
                        .object(["provider": .string("local"), "id": .string("one")]),
                        .object(["provider": .string("local"), "id": .string("blocked"), "manualSelectionAllowed": .boolean(false)])
                    ])])
                case "cron.add":
                    #expect(params["agentId"] == .string("main"))
                    #expect(params["delivery"] == .object(["mode": .string("none")]))
                    #expect(params["payload"]?.object?["toolsAllow"] == .array(allowed))
                    #expect(params["payload"]?.object?["model"] == .string("local/one"))
                    #expect(params["schedule"]?.object?["tz"] == .string("Asia/Tokyo"))
                    job = params
                    job["id"] = .string("daily")
                    job["configRevision"] = .string("revision")
                    job["enabled"] = .boolean(false)
                    actions.append(method)
                    return .object(job)
                case "cron.get": return .object(job)
                case "cron.list":
                    return .object(["jobs": .array([.object(job)]), "offset": .integer(0), "hasMore": .boolean(false)])
                case "cron.update":
                    #expect(params["expectedConfigRevision"] == .string("revision"))
                    var patch = try #require(params["patch"]?.object)
                    if let change = patch["payload"]?.object {
                        #expect(change["toolsAllow"] == nil)
                        var turn = try #require(job["payload"]?.object)
                        turn.merge(change) { _, new in new }
                        patch["payload"] = .object(turn)
                    }
                    job.merge(patch) { _, new in new }
                    actions.append(method)
                    return .object(job)
                case "cron.run":
                    #expect(params == ["id": .string("daily"), "mode": .string("force")])
                    actions.append(method)
                    return .object(["ok": .boolean(true), "enqueued": .boolean(true)])
                case "cron.remove":
                    #expect(params["expectedConfigRevision"] == .string("revision"))
                    actions.append(method)
                    return .object(["removed": .boolean(true)])
                default: throw DirectHermesError.invalidResponse
                }
            }
        }
    }

    private var fields: Object {
        ["name": .string("Daily"), "prompt": .string("Summarize"), "schedule": .string("0 8 * * *"),
         "timezone": .string("Asia/Tokyo"), "model": .string("local/one"), "paused": .boolean(true),
         "deliver": .string("local")]
    }

    @Test func createsListsEditsRunsAndDeletesWithoutExpandingToolPolicy() async throws {
        let fixture = Fixture()
        let workspace = fixture.workspace()
        let root = "/api/cron/jobs"
        let added = try await workspace.http(.init(path: root, method: .post, body: fields))
        #expect(added?.object?["openclaw_timezone"] == .string("Asia/Tokyo"))
        #expect(added?.object?["openclaw_tools"] == .boolean(false))
        #expect(added?.object?["model"] == .string("one"))
        let list = try await workspace.http(.init(path: root, method: .get))
        #expect(list?.object?["jobs"]?.array?.count == 1)
        var changes = fields
        changes["timezone"] = nil
        changes["prompt"] = .string("New instructions")
        let path = root + "/daily"
        let updated = try await workspace.http(.init(path: path, method: .put, body: ["updates": .object(changes)]))
        #expect(updated?.object?["openclaw_timezone"] == .string("Asia/Tokyo"))
        _ = try await workspace.http(.init(path: path + "/resume", method: .post))
        let started = try await workspace.http(.init(path: path + "/trigger", method: .post))
        #expect(started?.object?["last_status"] == nil)
        _ = try await workspace.http(.init(path: path, method: .delete))
        #expect(fixture.actions == ["cron.add", "cron.update", "cron.update", "cron.run", "cron.remove"])
    }

    @Test func rejectsExternalDeliveryPolicyChangesAndUnconfiguredModels() async throws {
        let fixture = Fixture()
        let workspace = fixture.workspace()
        let root = "/api/cron/jobs"
        for denied in [["deliver": JSON.string("webhook:private")], ["model": .string("local/blocked")],
                       ["timezone": .string("Invalid/Zone")], ["command": .string("script")]] {
            let body = fields.merging(denied) { _, new in new }
            await #expect(throws: WorkspaceClientError.self) {
                _ = try await workspace.http(.init(path: root, method: .post, body: body))
            }
        }
        fixture.allowed = [.string("*")]
        var request = fields
        request["allow_bot_tools"] = .boolean(true)
        _ = try await workspace.http(.init(path: root, method: .post, body: request))
        await #expect(throws: WorkspaceClientError.self) {
            _ = try await workspace.http(.init(path: root + "/daily", method: .put, body: ["updates": .object(request)]))
        }
        fixture.job["delivery"] = .object(["mode": .string("announce"), "to": .string("private")])
        let details = try await workspace.http(.init(path: root + "/daily", method: .get))
        #expect(details?.object?["deliver"] == .string("OpenClaw"))
        #expect(details?.object?["openclaw_managed"] == .boolean(false))
        await #expect(throws: WorkspaceClientError.self) {
            _ = try await workspace.http(.init(path: root + "/daily/trigger", method: .post))
        }
        #expect(fixture.actions == ["cron.add"])
    }
}
