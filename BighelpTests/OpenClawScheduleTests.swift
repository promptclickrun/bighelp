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
                case "channels.status":
                    return .object(["channels": .object([
                        "slack": .object(["configured": .boolean(true), "enabled": .boolean(true),
                                          "token": .string("do-not-display")]),
                        "discord": .object(["configured": .boolean(true), "enabled": .boolean(false)])
                    ])])
                case "cron.add":
                    #expect(params["agentId"] == .string("main"))
                    if params["payload"]?.object?["kind"] == .string("agentTurn") {
                        #expect(params["delivery"] == .object(["mode": .string("none")]))
                        #expect(params["payload"]?.object?["toolsAllow"] == .array(allowed))
                        #expect(params["payload"]?.object?["model"] == .string("local/one"))
                    } else {
                        #expect(params["enabled"] == .boolean(false))
                    }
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
        let review = [URLQueryItem(name: "expected_revision", value: "revision")]
        let added = try await workspace.http(.init(path: root, method: .post, body: fields))
        #expect(added?.object?["openclaw_timezone"] == .string("Asia/Tokyo"))
        #expect(added?.object?["openclaw_tools"] == .boolean(false))
        #expect(added?.object?["model"] == .string("one"))
        let list = try await workspace.http(.init(path: root, method: .get))
        #expect(list?.object?["jobs"]?.array?.count == 1)
        var changes = fields
        changes["openclaw_schedule"] = .object(["kind": .string("agentTurn"), "mode": .string("keep"), "revision": .string("revision")])
        changes["timezone"] = nil
        changes["prompt"] = .string("New instructions")
        let path = root + "/daily"
        let updated = try await workspace.http(.init(path: path, method: .put, body: ["updates": .object(changes)]))
        #expect(updated?.object?["openclaw_timezone"] == .string("Asia/Tokyo"))
        _ = try await workspace.http(.init(path: path + "/resume", method: .post, query: review))
        let started = try await workspace.http(.init(path: path + "/trigger", method: .post, query: review))
        #expect(started?.object?["last_status"] == nil)
        _ = try await workspace.http(.init(path: path, method: .delete, query: review))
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
        fixture.job["delivery"] = .object(["mode": .string("announce"), "to": .string("private"), "accountId": .string("saved-account")])
        let details = try await workspace.http(.init(path: root + "/daily", method: .get))
        #expect(details?.object?["deliver"] == .string("OpenClaw"))
        #expect(details?.object?["openclaw_managed"] == .boolean(true))
        #expect(details?.object?["openclaw_delivery_editable"] == .boolean(false))
        await #expect(throws: WorkspaceClientError.self) {
            _ = try await workspace.http(.init(path: root + "/daily/trigger", method: .post))
        }
        var edit = fields
        edit["openclaw_schedule"] = .object(["kind": .string("agentTurn"), "mode": .string("none"),
            "revision": .string("revision"), "acknowledged": .boolean(true)])
        await #expect(throws: WorkspaceClientError.self) {
            _ = try await workspace.http(.init(path: root + "/daily", method: .put, body: ["updates": .object(edit)]))
        }
        #expect(fixture.actions == ["cron.add"])
    }

    @Test func reviewedScriptsCommandsAndSharedEventsKeepDestinationsAndRejectStaleRuns() async throws {
        let fixture = Fixture()
        let workspace = fixture.workspace()
        let root = "/api/cron/jobs"
        let targets = try await workspace.http(.init(path: "/api/cron/delivery-targets", method: .get))
        #expect(targets?.object?["targets"]?.array?.compactMap { $0.object?["id"]?.string } == ["local", "slack"])
        #expect(!String(describing: targets).contains("do-not-display"))
        for kind in ["script", "command", "systemEvent"] {
            var body = fields
            body["model"] = nil
            body["paused"] = nil
            body["prompt"] = .string(kind == "command" ? #"["date", "-u"]"# : "Example")
            var config: Object = ["kind": .string(kind), "mode": .string("none")]
            if kind == "script" {
                config["mode"] = .string("webhook")
                config["to"] = .string("https://example.invalid/sensitive-path")
            }
            if kind == "command" {
                config["mode"] = .string("announce")
                config["channel"] = .string("slack")
                config["to"] = .string("channel:C123")
            }
            body["openclaw_schedule"] = .object(config)
            await #expect(throws: WorkspaceClientError.self) {
                _ = try await workspace.http(.init(path: root, method: .post, body: body))
            }
            config["acknowledged"] = .boolean(true)
            body["openclaw_schedule"] = .object(config)
            let result = try await workspace.http(.init(path: root, method: .post, body: body))
            #expect(result?.object?["openclaw_kind"] == .string(kind))
            #expect(result?.object?["openclaw_managed"] == .boolean(true))
            #expect(!String(describing: result).contains("sensitive-path"))
            #expect(fixture.job["sessionTarget"] == .string(kind == "systemEvent" ? "main" : "isolated"))
            let payload = fixture.job["payload"]
            let delivery = fixture.job["delivery"]
            if kind == "command" { #expect(payload?.object?["argv"] == .array([.string("date"), .string("-u")])) }
            config = ["kind": .string(kind), "mode": .string("keep"), "acknowledged": .boolean(true),
                      "revision": .string("revision")]
            body["openclaw_schedule"] = .object(config)
            if kind != "systemEvent" { body["prompt"] = .string("") }
            body["name"] = .string("Renamed")
            _ = try await workspace.http(.init(path: root + "/daily", method: .put, body: ["updates": .object(body)]))
            #expect(fixture.job["payload"] == payload)
            #expect(fixture.job["delivery"] == delivery)
            await #expect(throws: WorkspaceClientError.self) {
                _ = try await workspace.http(.init(path: root + "/daily/trigger", method: .post,
                    query: [.init(name: "expected_revision", value: "stale")]))
            }
            _ = try await workspace.http(.init(path: root + "/daily/trigger", method: .post,
                query: [.init(name: "expected_revision", value: "revision")]))
        }
        #expect(fixture.actions.filter { $0 == "cron.run" }.count == 3)
    }

    @Test(arguments: ["implicit", "remembered", "main-event", "shared", "failure-route"])
    func nativeJobsKeepTheirExistingOwnerDeliveryAndExecutionPolicy(_ scenario: String) async throws {
        let fixture = Fixture()
        let workspace = fixture.workspace()
        let path = "/api/cron/jobs/daily"
        let review = [URLQueryItem(name: "expected_revision", value: "revision")]
        let kind = scenario == "main-event" ? "systemEvent" : "agentTurn"
        fixture.job = [
            "id": .string("daily"), "name": .string("Native"), "enabled": .boolean(true),
            "canManage": .boolean(true), "configRevision": .string("revision"),
            "ownerProfileId": .string("gateway-owner"),
            "schedule": .object(["kind": .string("every"), "everyMs": .integer(30_000), "anchorMs": .integer(42)]),
            "sessionTarget": .string(scenario == "main-event" ? "main" : scenario == "shared" ? "session:agent:main:main" : "isolated"),
            "payload": kind == "agentTurn" ? .object(["kind": .string(kind), "message": .string("Original"),
                "thinking": .string("high"), "timeoutSeconds": .integer(360), "toolsAllow": .array([.string("read")])])
                : .object(["kind": .string(kind), "text": .string("Original")]),
            "deleteAfterRun": .boolean(false), "wakeMode": .string("next-heartbeat")
        ]
        if scenario != "implicit" && scenario != "main-event" { fixture.job["agentId"] = .string("main") }
        if scenario != "main-event" {
            fixture.job["delivery"] = .object(scenario == "remembered" ? ["mode": .string("announce"), "channel": .string("last")]
                : scenario == "failure-route" ? ["mode": .string("announce"), "channel": .string("slack"), "to": .string("C123"),
                 "accountId": .string("saved-account"), "failureDestination": .object(["to": .string("private")])]
                : ["mode": .string("announce")])
        }
        let initial = fixture.job
        let detail = try #require(try await workspace.http(.init(path: path, method: .get)))
        let task = try DirectHermesScheduledTaskCodec.task(detail, profile: "default")
        let presentation = ScheduledTaskPresentation(task: task, agentName: "Bot")
        #expect(presentation.action(.edit).isEnabled)
        #expect(presentation.action(.pauseOrResume).isEnabled)
        #expect(presentation.action(.runNow).isEnabled)
        #expect(presentation.action(.delete).isEnabled)
        #expect(!presentation.action(.duplicate).isEnabled)
        #expect(!String(describing: detail).contains("saved-account"))
        let updates: Object = ["name": .string("Native renamed"), "prompt": .string("Updated"),
            "schedule": .string("every 0.5m"), "deliver": .string("local"),
            "openclaw_schedule": .object(["kind": .string(kind), "mode": .string("keep"),
                "revision": .string("revision"), "acknowledged": .boolean(true)])]
        _ = try await workspace.http(.init(path: path, method: .put, body: ["updates": .object(updates)]))
        for key in ["agentId", "ownerProfileId", "schedule", "sessionTarget", "delivery", "deleteAfterRun", "wakeMode"] {
            #expect(initial[key] == fixture.job[key])
        }
        for key in ["thinking", "timeoutSeconds", "toolsAllow"] {
            #expect(initial["payload"]?.object?[key] == fixture.job["payload"]?.object?[key])
        }
        #expect(fixture.job["payload"]?.object?[kind == "agentTurn" ? "message" : "text"] == .string("Updated"))
        _ = try await workspace.http(.init(path: path + "/pause", method: .post, query: review))
        _ = try await workspace.http(.init(path: path + "/resume", method: .post, query: review))
        _ = try await workspace.http(.init(path: path + "/trigger", method: .post, query: review))
        _ = try await workspace.http(.init(path: path, method: .delete, query: review))
        #expect(fixture.actions == ["cron.update", "cron.update", "cron.update", "cron.run", "cron.remove"])
    }

    @Test(arguments: ["unknown", "reauthorization", "denied", "missing-revision"])
    func nativeUnsupportedJobsOnlyOfferSafeAuthorizedActions(_ scenario: String) async throws {
        let fixture = Fixture()
        let workspace = fixture.workspace()
        let path = "/api/cron/jobs/daily"
        let review = [URLQueryItem(name: "expected_revision", value: "revision")]
        fixture.job = [
            "id": .string("daily"), "name": .string("Native"), "enabled": .boolean(true),
            "configRevision": .string("revision"), "canManage": .boolean(true),
            "schedule": .object(["kind": .string("every"), "everyMs": .integer(60_000)]),
            "sessionTarget": .string("isolated"),
            "payload": .object(["kind": .string(scenario == "unknown" ? "gatewayStream" : "agentTurn"), "message": .string("Original")])
        ]
        if scenario == "reauthorization" { fixture.job["reauthorizationRequired"] = .boolean(true) }
        if scenario == "denied" { fixture.job["canManage"] = .boolean(false) }
        if scenario == "missing-revision" { fixture.job["configRevision"] = nil }
        let detail = try #require(try await workspace.http(.init(path: path, method: .get)))
        let task = try DirectHermesScheduledTaskCodec.task(detail, profile: "default")
        let presentation = ScheduledTaskPresentation(task: task, agentName: "Bot")
        let allowed = scenario == "unknown" || scenario == "reauthorization"
        #expect(!presentation.action(.edit).isEnabled)
        #expect(!presentation.action(.runNow).isEnabled)
        #expect(presentation.action(.pauseOrResume).isEnabled == allowed)
        #expect(presentation.action(.delete).isEnabled == allowed)
        await #expect(throws: WorkspaceClientError.self) {
            _ = try await workspace.http(.init(path: path + "/trigger", method: .post, query: review))
        }
        await #expect(throws: WorkspaceClientError.self) {
            _ = try await workspace.http(.init(path: path + "/resume", method: .post, query: review))
        }
        if allowed {
            _ = try await workspace.http(.init(path: path + "/pause", method: .post, query: review))
            _ = try await workspace.http(.init(path: path, method: .delete, query: review))
            #expect(fixture.actions == ["cron.update", "cron.remove"])
        } else {
            await #expect(throws: WorkspaceClientError.self) {
                _ = try await workspace.http(.init(path: path + "/pause", method: .post, query: review))
            }
            await #expect(throws: WorkspaceClientError.self) {
                _ = try await workspace.http(.init(path: path, method: .delete, query: review))
            }
            #expect(fixture.actions.isEmpty)
        }
    }

}
