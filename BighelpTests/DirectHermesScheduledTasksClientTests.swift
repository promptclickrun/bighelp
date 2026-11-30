import Foundation
import Testing
@testable import Bighelp

@MainActor
struct DirectHermesScheduledTasksClientTests {
    @Test func allProfilesAreReadIndividuallyWithoutSuppressingFailures() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.profilesList] = [.success(["profiles": .array([
            .object(["name": .string("research")]), .object(["name": .string("writing")])
        ])])]
        transport.responses[.scheduledTasksList] = [
            .success(["jobs": .array([.object(job())])]),
            .success(["jobs": .array([.object(job(id: "job-2", profile: "writing"))])])
        ]
        let tasks = try await client(transport).list(agentID: nil)
        #expect(tasks.map(\.agentID) == ["research", "writing"])
        #expect(transport.calls.map(\.payload) == [
            ["include_sessions": .boolean(false)], ["profile": .string("research")], ["profile": .string("writing")]
        ])
    }

    @Test func failedProfileDoesNotBecomeSuccessfulPartialCatalog() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.profilesList] = [.success(["profiles": .array([
            .object(["name": .string("research")]), .object(["name": .string("writing")])
        ])])]
        transport.responses[.scheduledTasksList] = [.success(["jobs": .array([])]), .failure(.transportUnavailable)]
        await #expect(throws: WorkspaceClientError.transportUnavailable) { try await client(transport).list(agentID: nil) }
    }

    @Test func duplicateNativeIDsAcrossProfilesKeepBothRowsAndExactMutationOwner() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.profilesList] = [.success(["profiles": .array([
            .object(["name": .string("research")]), .object(["name": .string("writing")])
        ])])]
        transport.responses[.scheduledTasksList] = [
            .success(["jobs": .array([.object(job())])]),
            .success(["jobs": .array([.object(job(profile: "writing"))])])
        ]
        let adapter = client(transport)
        let tasks = try await adapter.list(agentID: nil)
        #expect(tasks.count == 2)
        #expect(tasks.allSatisfy { $0.id == "job-1" })
        #expect(Set(tasks.map(\.identity)).count == 2)
        #expect(transport.calls.map(\.operation) == [.profilesList, .scheduledTasksList, .scheduledTasksList])
        #expect(transport.calls[1].payload == ["profile": .string("research")])
        #expect(transport.calls[2].payload == ["profile": .string("writing")])
        transport.responses[.scheduledTaskPause] = [.success(job(profile: "writing", enabled: false, state: "paused"))]
        let updated = try await adapter.setPaused(true, id: "job-1", agentID: "writing")
        #expect(updated.id == "job-1")
        #expect(updated.agentID == "writing")
        #expect(transport.calls.last?.payload == ["profile": .string("writing"), "id": .string("job-1")])
    }

    @Test func scopedReadRejectsAnotherProfilesTask() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.scheduledTasksList] = [.success(["jobs": .array([.object(job(profile: "writing"))])])]
        await #expect(throws: WorkspaceClientError.invalidResponse) { try await client(transport).list(agentID: "research") }
    }

    @Test func createUsesCanonicalScheduleAndNativeFields() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.scheduledTaskDeliveryTargets] = [.success(targets())]
        transport.responses[.scheduledTaskCreate] = [.success(job())]
        let result = try await client(transport).create(draft())
        #expect(result.id == "job-1")
        #expect(transport.calls.last?.payload == [
            "profile": .string("research"), "name": .string("Morning brief"), "prompt": .string("Summarize the day."),
            "schedule": .string("0 8 * * *"), "deliver": .string("local")
        ])
        #expect(result.schedule.requestedTimeZoneID == nil)
    }

    @Test func updateKeepsProfileOutsideNativeUpdatesObject() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.scheduledTaskDeliveryTargets] = [.success(targets())]
        transport.responses[.scheduledTaskUpdate] = [.success(job())]
        let changes = ScheduledTaskChanges(name: "Morning brief", instructions: "Summarize the day.",
            schedule: schedule, deliveryTarget: "local")
        _ = try await client(transport).update(id: "job-1", agentID: "research", changes: changes)
        #expect(transport.calls.last?.payload["profile"] == .string("research"))
        #expect(transport.calls.last?.payload["id"] == .string("job-1"))
        #expect(transport.calls.last?.payload["updates"]?.object?["profile"] == nil)
        #expect(transport.calls.last?.payload["updates"]?.object?["prompt"] == .string("Summarize the day."))
    }

    @Test func partialCreateFailureIsNeverRetriedOrReportedAsSuccess() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.scheduledTaskDeliveryTargets] = [.success(targets())]
        transport.responses[.scheduledTaskCreate] = [.failure(.outcomeUnknown)]
        await #expect(throws: WorkspaceClientError.outcomeUnknown) { try await client(transport).create(draft()) }
        #expect(transport.calls.filter { $0.operation == .scheduledTaskCreate }.count == 1)
    }

    @Test func mutationRejectsChangedIdentityAndUnappliedContent() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.scheduledTaskPause] = [.success(job(id: "other", enabled: false, state: "paused"))]
        await #expect(throws: WorkspaceClientError.outcomeUnknown) {
            try await client(transport).setPaused(true, id: "job-1", agentID: "research")
        }
        transport.responses[.scheduledTaskDeliveryTargets] = [.success(targets())]
        var unchanged = job()
        unchanged["prompt"] = .string("A different instruction")
        transport.responses[.scheduledTaskCreate] = [.success(unchanged)]
        await #expect(throws: WorkspaceClientError.outcomeUnknown) { try await client(transport).create(draft()) }
    }

    @Test func pauseMustActuallyBePausedAndResumeMustBeActive() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.scheduledTaskPause] = [.success(job())]
        await #expect(throws: WorkspaceClientError.outcomeUnknown) {
            try await client(transport).setPaused(true, id: "job-1", agentID: "research")
        }
        transport.responses[.scheduledTaskResume] = [.success(job(enabled: false, state: "paused"))]
        await #expect(throws: WorkspaceClientError.outcomeUnknown) {
            try await client(transport).setPaused(false, id: "job-1", agentID: "research")
        }
    }

    @Test func runReturnsActualResumedAndCompletedState() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.scheduledTaskRun] = [
            .success(job()),
            .success(job(enabled: false, state: "completed"))
        ]
        let adapter = client(transport)
        #expect(try await adapter.runNow(id: "job-1", agentID: "research").status == .active)
        let completed = try await adapter.runNow(id: "job-1", agentID: "research")
        #expect(completed.status == .completed)
        #expect(!completed.isPaused)
        let presentation = ScheduledTaskPresentation(task: completed, agentName: "Research")
        #expect(!presentation.action(.runNow).isEnabled)
        #expect(!presentation.action(.pauseOrResume).isEnabled)
        #expect(!presentation.action(.edit).isEnabled)
        #expect(presentation.nextRunCopy.contains("Completed"))
    }

    /// The script stays on the computer: the app keeps its file name, never its path. An edit
    /// leaves the script alone; a copy would lose it, so only Duplicate is blocked.
    @Test func aScriptTaskShowsItsScriptAndCanBeEditedButNotDuplicated() throws {
        var payload = job(state: "error")
        payload["no_agent"] = .boolean(true)
        payload["script"] = .string("/private/synthetic-script.sh")
        let task = try DirectHermesScheduledTaskCodec.task(.object(payload), profile: "research")
        #expect(task.status == .failed)
        #expect(task.hostExecution == ScheduledTaskHostExecution(scriptName: "synthetic-script.sh", runsWithoutAgent: true))
        #expect(!String(describing: task).contains("/private/"))
        let presentation = ScheduledTaskPresentation(task: task, agentName: "Research")
        #expect(presentation.action(.edit).isEnabled)
        #expect(!presentation.action(.duplicate).isEnabled)
    }

    @Test func hostExecutionKeepsNamesAndSkipsSkillsItCannotRead() {
        let execution = DirectHermesScheduledTaskCodec.hostExecution(
            script: #"C:\jobs\nightly.ps1"#,
            skills: [.string("ongoing-entity-loop"), .integer(3), .string(String(repeating: "x", count: 200)), .string(" ")],
            noAgent: false)
        #expect(execution == ScheduledTaskHostExecution(scriptName: "nightly.ps1", skills: ["ongoing-entity-loop"]))
        #expect(DirectHermesScheduledTaskCodec.hostExecution(script: "", skills: [], noAgent: false) == nil)
        #expect(DirectHermesScheduledTaskCodec.hostExecution(script: nil, skills: [.integer(3)], noAgent: false) == nil)
    }

    @Test func oneShotRepeatLimitDecodesFromHermesJobPayload() throws {
        var pendingRow = job(id: "oneshot-1", profile: "operator", enabled: true, state: "scheduled")
        pendingRow["schedule"] = .object(["kind": .string("interval"), "minutes": .integer(1), "display": .string("every 1m")])
        pendingRow["schedule_display"] = .string("every 1m")
        pendingRow["repeat"] = .object(["times": .integer(1), "completed": .integer(0)])
        let pending = try DirectHermesScheduledTaskCodec.task(.object(pendingRow), profile: "operator")
        #expect(pending.repeatLimit == 1)
        #expect(pending.status == .active)
        #expect(ScheduledTaskCopy.friendlySchedule(pending) == "Once")
        #expect(ScheduledTaskCopy.routineDetail(pending) == "Once")

        var doneRow = pendingRow
        doneRow["enabled"] = .boolean(false)
        doneRow["state"] = .string("completed")
        doneRow["repeat"] = .object(["times": .integer(1), "completed": .integer(1)])
        let done = try DirectHermesScheduledTaskCodec.task(.object(doneRow), profile: "operator")
        #expect(done.repeatLimit == 1)
        #expect(done.status == .completed)
        #expect(ScheduledTaskCopy.friendlySchedule(done) == "Completed")
        #expect(ScheduledTaskCopy.routineDetail(done) == "Completed")

        var unlimitedRow = pendingRow
        unlimitedRow["repeat"] = .object(["times": .null, "completed": .integer(0)])
        let unlimited = try DirectHermesScheduledTaskCodec.task(.object(unlimitedRow), profile: "operator")
        #expect(unlimited.repeatLimit == nil)
        #expect(ScheduledTaskCopy.friendlySchedule(unlimited) == "Every minute")
        #expect(ScheduledTaskCopy.routineDetail(unlimited) == "Every minute")
    }

    /// Retiming a script task keeps its blank instructions: the script is the job, and Hermes
    /// keeps every field the update leaves out. A new task still needs instructions.
    @Test func blankInstructionsAreSentOnlyAsAnUpdate() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.scheduledTaskDeliveryTargets] = [.success(targets())]
        var saved = job()
        saved["prompt"] = .string("")
        saved["script"] = .string("nightly.sh")
        saved["no_agent"] = .boolean(true)
        transport.responses[.scheduledTaskUpdate] = [.success(saved)]
        let changes = ScheduledTaskChanges(name: "Morning brief", instructions: " ", schedule: schedule, deliveryTarget: "local")
        let task = try await client(transport).update(id: "job-1", agentID: "research", changes: changes)
        let updates = transport.calls.last?.payload["updates"]?.object
        #expect(updates?["prompt"] == .string(""))
        #expect(updates?["script"] == nil && updates?["no_agent"] == nil && updates?["skills"] == nil)
        #expect(task.hostExecution?.scriptName == "nightly.sh")

        var blank = draft()
        blank.instructions = ""
        await #expect(throws: (any Error).self) { try await client(transport).create(blank) }
        #expect(!transport.calls.contains { $0.operation == .scheduledTaskCreate })
    }

    @Test func implicitHomeDeliveryRequiresServingProfileProof() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.scheduledTaskDeliveryTargets] = [.success(targets())]
        var requested = draft()
        requested.deliveryTarget = "loopdy"
        await #expect(throws: WorkspaceClientError.unavailable(.identityContextUnavailable)) {
            try await client(transport, servingProfile: nil).create(requested)
        }
        #expect(!transport.calls.contains { $0.operation == .scheduledTaskCreate })
    }

    @Test func explicitDeliveryIsNativeCatalogValidatedNotSilentlyReplaced() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.scheduledTaskDeliveryTargets] = [.success(targets()), .success(targets())]
        var requested = draft()
        requested.deliveryTarget = "unknown:channel"
        await #expect(throws: ScheduledTasksError.invalidDeliveryTarget) { try await client(transport).create(requested) }
        requested.deliveryTarget = "loopdy:sample-channel"
        var created = job()
        created["deliver"] = .string(requested.deliveryTarget)
        transport.responses[.scheduledTaskCreate] = [.success(created)]
        let result = try await client(transport, servingProfile: nil).create(requested)
        #expect(result.deliveryTarget == "loopdy:sample-channel")
    }

    @Test func deletionRequiresExactProfileReadbackAbsence() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.scheduledTaskDelete] = [.success(["ok": .boolean(true)])]
        transport.responses[.scheduledTasksList] = [.success(["jobs": .array([.object(job())])])]
        await #expect(throws: WorkspaceClientError.outcomeUnknown) {
            try await client(transport).delete(id: "job-1", agentID: "research")
        }
        #expect(transport.calls.last?.payload == ["profile": .string("research")])
    }

    @Test func ownerChangeBeforeMutationDoesNotSend() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.scheduledTaskDeliveryTargets] = [.success(targets())]
        transport.replaceOwnerAfterResponse = true
        await #expect(throws: WorkspaceClientError.ownerChanged) { try await client(transport).create(draft()) }
        #expect(transport.calls.map(\.operation) == [.scheduledTaskDeliveryTargets])
    }

    @Test func missingMutationCapabilityDoesNotProbeByWriting() async throws {
        let transport = try SchedulerPerformer()
        transport.allowMutations = false
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            try await client(transport).runNow(id: "job-1", agentID: "research")
        }
        #expect(transport.calls.isEmpty)
    }

    @Test func opaqueMutationIdentityMustMatchExactUTF8NotJustCanonicalText() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.scheduledTaskPause] = [.success(job(id: "cafe\u{0301}", enabled: false, state: "paused"))]
        await #expect(throws: WorkspaceClientError.outcomeUnknown) {
            try await client(transport).setPaused(true, id: "caf\u{00E9}", agentID: "research")
        }
    }

    /// Recent runs said "Hermes returned an unsupported or invalid response." for every task (#809):
    /// Hermes names a run `local-…` since its unified runtime, and a script-only run is a
    /// `cron_output:…` row without a profile. Answers captured from stock Hermes (`Fixtures/HermesCron`).
    @Test(arguments: ["runs-agent", "runs-script-only"])
    func recentRunsReadWhatHermesSends(_ vector: String) async throws {
        let transport = try SchedulerPerformer()
        let (jobID, response) = try Self.vector(vector)
        let http = CronHTTP(response)
        let runs = try await client(transport, http: http).runs(id: jobID, agentID: "default", limit: 20)
        #expect(runs.count == 1)
        #expect(runs.allSatisfy { $0.agentID == "default" && !$0.isActive && $0.endedAt != nil })
        #expect(http.paths == ["/api/cron/jobs/\(jobID)/runs"])
    }

    /// One row the app can't read leaves out that row, not the whole history.
    @Test func aRunRowThatDoesntReadIsLeftOut() async throws {
        let transport = try SchedulerPerformer()
        let (jobID, response) = try Self.vector("runs-agent")
        var payload = try #require(response.object)
        let row = try #require(payload["runs"]?.array?.first)
        payload["runs"] = .array([row, .object(["id": .string("broken")]), .string("not a row"), row])
        let runs = try await client(transport, http: CronHTTP(.object(payload)))
            .runs(id: jobID, agentID: "default", limit: 20)
        #expect(runs.map(\.id) == [row.object?["id"]?.string], "The broken row and the repeat are left out")
    }

    @Test func aJobsDetailCarriesItsLastRun() async throws {
        let transport = try SchedulerPerformer()
        let (_, response) = try Self.vector("job-detail")
        let task = try await client(transport, http: CronHTTP(response)).detail(id: "9980bf2edc0e", agentID: "default")
        #expect(task.lastResult == "ok")
        let ran = try #require(task.lastRun)
        #expect(abs(ran.timeIntervalSince(try #require(ISO8601DateFormatter().date(from: "2026-11-05T02:30:35Z")))) < 1)
    }

    /// "Last run: No runs yet" sat over a task whose last status was "ok" (#809). Without a time from
    /// Hermes, the newest run in the task's history gives it.
    @Test func lastRunFallsBackToTheNewestRun() async throws {
        let transport = try SchedulerPerformer()
        let (jobID, response) = try Self.vector("runs-agent")
        transport.responses[.profilesList] = [.success(["profiles": .array([.object(["name": .string("default")])])])]
        transport.responses[.scheduledTasksList] = [.success(["jobs": .array([.object(job(id: jobID, profile: "default"))])])]
        let store = ScheduledTasksStore(client: client(transport, http: CronHTTP(response)), initialAgentID: nil)
        await store.load()
        let task = try #require(store.task(id: jobID, agentID: "default"))
        #expect(store.lastRun(for: task) == nil)
        await store.loadRuns(id: jobID, agentID: "default")
        let newest = try #require(store.runs(for: task).first)
        #expect(store.lastRun(for: task) == newest.startedAt)
    }

    private static func vector(_ name: String) throws -> (jobID: String, response: BighelpJSONValue) {
        let url = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/HermesCron/\(name).json")
        let vector = try JSONDecoder().decode([String: BighelpJSONValue].self, from: Data(contentsOf: url))
        return (vector["jobID"]?.string ?? "", try #require(vector["response"]))
    }

    private var schedule: ScheduleInput { .daily(time: .init(hour: 8, minute: 0), timeZoneID: "UTC") }

    private func draft() -> ScheduledTaskDraft {
        .init(agentID: "research", name: "Morning brief", instructions: "Summarize the day.", schedule: schedule, deliveryTarget: "local")
    }

    private func client(_ transport: SchedulerPerformer, servingProfile: String? = "research",
                        http: CronHTTP? = nil) -> DirectHermesScheduledTasksClient {
        .init(workspace: transport, owner: transport.owner!, currentOwner: { transport.owner }, servingProfileID: servingProfile,
              http: http)
    }

    private func targets() -> [String: BighelpJSONValue] {
        ["targets": .array([
            .object(["id": .string("local"), "name": .string("Local"), "home_target_set": .boolean(true)]),
            .object(["id": .string("loopdy"), "name": .string("bighelp"), "home_target_set": .boolean(true)])
        ])]
    }

    @Test func runResultReadsSessionDetailAndHistoryWithoutTriggeringRun() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.sessionDetail] = [.success([
            "id": .string("cron_job-1_1744876800"),
            "profile": .string("research"),
            "source": .string("cron"),
            "title": .string("Morning brief"),
            "model": .string("claude-sonnet-4"),
            "status": .string("completed"),
            "started_at": .number(1_744_876_800),
            "ended_at": .number(1_744_876_825),
            "is_active": .boolean(false),
        ])]
        transport.responses[.sessionHistory] = [.success([
            "session_id": .string("cron_job-1_1744876800"),
            "profile": .string("research"),
            "messages": .array([
                .object(["id": .integer(1), "session_id": .string("cron_job-1_1744876800"), "role": .string("user"), "content": .string("Summarize the day."), "timestamp": .number(1_744_876_800)]),
                .object(["id": .integer(2), "session_id": .string("cron_job-1_1744876800"), "role": .string("assistant"), "content": .string("## Daily Summary\n\nAll checks passed."), "timestamp": .number(1_744_876_825)]),
            ]),
            "pagination": .object(["offset": .integer(0), "limit": .integer(100), "order": .string("oldest"), "returned": .integer(2)]),
        ])]

        let result = try await client(transport).runResult(sessionID: "cron_job-1_1744876800", agentID: "research")
        #expect(result.runID == "cron_job-1_1744876800")
        #expect(result.output == "## Daily Summary\n\nAll checks passed.")
        #expect(result.prompt == "Summarize the day.")
        #expect(result.status == .completed)
        #expect(transport.calls.map(\.operation) == [.sessionDetail, .sessionHistory])
        #expect(!transport.calls.contains(where: { $0.operation == .scheduledTaskRun || $0.operation == .sessionResume }))
    }

    @Test func runResultAdoptsCompactionSuccessorSessionIDAcrossHistoryPages() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.sessionDetail] = [.success([
            "id": .string("cron_job-1_1744876800"),
            "profile": .string("research"),
            "source": .string("cron"),
            "status": .string("completed"),
            "started_at": .number(1_744_876_800),
            "ended_at": .number(1_744_876_825),
            "is_active": .boolean(false),
        ])]
        transport.responses[.sessionHistory] = [
            .success([
                "session_id": .string("cron_job-1_1744876800_compacted"),
                "profile": .string("research"),
                "messages": .array([
                    .object(["id": .integer(1), "session_id": .string("cron_job-1_1744876800_compacted"), "role": .string("user"), "content": .string("Summarize the day."), "timestamp": .number(1_744_876_800)]),
                ]),
                "pagination": .object(["offset": .integer(0), "limit": .integer(100), "order": .string("oldest"), "returned": .integer(1), "has_more": .boolean(true)]),
            ]),
            .success([
                "session_id": .string("cron_job-1_1744876800_compacted"),
                "profile": .string("research"),
                "messages": .array([
                    .object(["id": .integer(2), "session_id": .string("cron_job-1_1744876800_compacted"), "role": .string("assistant"), "content": .string("Compacted summary ready."), "timestamp": .number(1_744_876_825)]),
                ]),
                "pagination": .object(["offset": .integer(1), "limit": .integer(100), "order": .string("oldest"), "returned": .integer(1), "has_more": .boolean(false)]),
            ]),
        ]

        let result = try await client(transport).runResult(sessionID: "cron_job-1_1744876800", agentID: "research")
        #expect(result.runID == "cron_job-1_1744876800")
        #expect(result.output == "Compacted summary ready.")
        let historyCalls = transport.calls.filter { $0.operation == .sessionHistory }
        #expect(historyCalls.count == 2)
        #expect(historyCalls[0].payload["session_id"] == .string("cron_job-1_1744876800"))
        #expect(historyCalls[1].payload["session_id"] == .string("cron_job-1_1744876800_compacted"))
    }

    @Test func runResultRequiresSessionsReadCapability() async throws {
        let transport = try SchedulerPerformer()
        transport.allowSessionsRead = false
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            try await client(transport).runResult(sessionID: "cron_job-1_1744876800", agentID: "research")
        }
        #expect(transport.calls.isEmpty)
    }

    @Test func http404SessionReadRefusalMapsToNotFoundAndUnavailable() throws {
        let request = DirectHermesHTTPRequest(path: "/api/sessions/cron_job-1_pruned", method: .get)
        let url = try #require(URL(string: "https://example.test/api/sessions/cron_job-1_pruned"))
        let jsonHTTP = try #require(HTTPURLResponse(
            url: url,
            statusCode: 404,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ))
        let jsonResponse = DirectHermesHTTP.Response(
            http: jsonHTTP,
            body: Data(#"{"detail":"Session not found"}"#.utf8)
        )
        let refusal = try #require(DirectHermesHTTP.sessionReadNotFound(request, jsonResponse))
        let mapped = DirectHermesWorkspaceClient.workspaceError(refusal, for: .sessionDetail)
        guard case WorkspaceClientError.rejected(code: "not_found", message: _) = mapped else {
            Issue.record("Expected WorkspaceClientError.rejected(code: not_found), got \(mapped)")
            return
        }

        // An HTML proxy/gate 404 page is NOT treated as a Hermes pruned-session refusal.
        let htmlHTTP = try #require(HTTPURLResponse(
            url: url,
            statusCode: 404,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/html"]
        ))
        let htmlResponse = DirectHermesHTTP.Response(http: htmlHTTP, body: Data("<html>404</html>".utf8))
        #expect(DirectHermesHTTP.sessionReadNotFound(request, htmlResponse) == nil)
    }

    @Test func runResultMapsNotFoundToUnavailableError() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.sessionDetail] = [.failure(.rejected(code: "not_found"))]
        await #expect(throws: ScheduledTaskRunLoadError.unavailable) {
            try await client(transport).runResult(sessionID: "cron_job-1_pruned", agentID: "research")
        }
    }

    @Test func runResultAcceptsMultiRotationCompactedParentChainWithoutLineageArray() async throws {
        let transport = try SchedulerPerformer()
        // s0 -> s1 -> s2 (two compactions; history response has NO lineage array).
        transport.responses[.sessionDetail] = [
            // Initial detail for requested s0
            .success([
                "id": .string("cron_job-1_1744876800"),
                "profile": .string("research"),
                "title": .string("Multi-compacted brief"),
                "status": .string("completed"),
            ]),
            // Hop 1: detail for s2 -> parent s1
            .success([
                "id": .string("cron_job-1_1744876800_c2"),
                "profile": .string("research"),
                "parent_session_id": .string("cron_job-1_1744876800_c1"),
            ]),
            // Hop 2: detail for s1 -> parent s0
            .success([
                "id": .string("cron_job-1_1744876800_c1"),
                "profile": .string("research"),
                "parent_session_id": .string("cron_job-1_1744876800"),
            ]),
        ]
        transport.responses[.sessionHistory] = [.success([
            "session_id": .string("cron_job-1_1744876800_c2"),
            "profile": .string("research"),
            "messages": .array([
                .object([
                    "id": .integer(1),
                    "session_id": .string("cron_job-1_1744876800"),
                    "role": .string("user"),
                    "content": .string("Run deep audit."),
                    "timestamp": .number(1_744_876_800),
                ]),
                .object([
                    "id": .integer(2),
                    "session_id": .string("cron_job-1_1744876800_c1"),
                    "role": .string("assistant"),
                    "content": .string("Intermediate findings."),
                    "timestamp": .number(1_744_876_810),
                ]),
                .object([
                    "id": .integer(3),
                    "session_id": .string("cron_job-1_1744876800_c2"),
                    "role": .string("assistant"),
                    "content": .string("Final compacted result."),
                    "timestamp": .number(1_744_876_825),
                ]),
            ]),
            "pagination": .object([
                "offset": .integer(0),
                "limit": .integer(100),
                "order": .string("oldest"),
                "returned": .integer(3),
                "has_more": .boolean(false),
            ]),
        ])]

        let result = try await client(transport).runResult(sessionID: "cron_job-1_1744876800", agentID: "research")
        #expect(result.prompt == "Run deep audit.")
        #expect(result.output == "Final compacted result.")
        #expect(result.messages.count == 3)
    }

    @Test func runResultAcceptsCompactedAncestorAndSuccessorRowsWhileRejectingForeignSession() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.sessionDetail] = [.success([
            "id": .string("cron_job-1_1744876800"),
            "profile": .string("research"),
            "title": .string("Compacted brief"),
            "status": .string("completed"),
        ])]
        transport.responses[.sessionHistory] = [.success([
            "session_id": .string("cron_job-1_1744876800_compacted_2"),
            "profile": .string("research"),
            "lineage": .array([.string("cron_job-1_1744876800"), .string("cron_job-1_1744876800_compacted_2")]),
            "messages": .array([
                .object([
                    "id": .integer(1),
                    "session_id": .string("cron_job-1_1744876800"),
                    "role": .string("user"),
                    "content": .string("Run morning check."),
                    "timestamp": .number(1_744_876_800),
                ]),
                .object([
                    "id": .integer(2),
                    "session_id": .string("cron_job-1_1744876800_compacted_2"),
                    "role": .string("assistant"),
                    "content": .string("Compacted full result."),
                    "timestamp": .number(1_744_876_820),
                ]),
            ]),
            "pagination": .object([
                "offset": .integer(0),
                "limit": .integer(100),
                "order": .string("oldest"),
                "returned": .integer(2),
                "has_more": .boolean(false),
            ]),
        ])]

        let result = try await client(transport).runResult(sessionID: "cron_job-1_1744876800", agentID: "research")
        #expect(result.runID == "cron_job-1_1744876800")
        #expect(result.prompt == "Run morning check.")
        #expect(result.output == "Compacted full result.")

        // Foreign session rows not in the compacted lineage are still rejected.
        let foreignTransport = try SchedulerPerformer()
        foreignTransport.responses[.sessionDetail] = [.success([
            "id": .string("cron_job-1_1744876800"),
            "profile": .string("research"),
        ])]
        foreignTransport.responses[.sessionHistory] = [.success([
            "session_id": .string("cron_job-1_1744876800_compacted_2"),
            "profile": .string("research"),
            "messages": .array([
                .object([
                    "id": .integer(1),
                    "session_id": .string("unrelated_session_999"),
                    "role": .string("assistant"),
                    "content": .string("Injected text"),
                    "timestamp": .number(1_744_876_820),
                ]),
            ]),
            "pagination": .object([
                "offset": .integer(0),
                "limit": .integer(100),
                "order": .string("oldest"),
                "returned": .integer(1),
                "has_more": .boolean(false),
            ]),
        ])]
        await #expect(throws: WorkspaceClientError.invalidResponse) {
            try await client(foreignTransport).runResult(sessionID: "cron_job-1_1744876800", agentID: "research")
        }
    }

    @Test func runResultRejectsCrossProfileResponse() async throws {
        let transport = try SchedulerPerformer()
        transport.responses[.sessionDetail] = [.success([
            "id": .string("cron_job-1_1744876800"),
            "profile": .string("writing"),
        ])]
        await #expect(throws: WorkspaceClientError.invalidResponse) {
            try await client(transport).runResult(sessionID: "cron_job-1_1744876800", agentID: "research")
        }
    }

    private func job(id: String = "job-1", profile: String = "research", enabled: Bool = true, state: String = "scheduled") -> [String: BighelpJSONValue] {
        ["id": .string(id), "profile": .string(profile), "name": .string("Morning brief"),
         "prompt": .string("Summarize the day."), "deliver": .string("local"),
         "schedule": .object(["kind": .string("cron"), "expr": .string("0 8 * * *")]),
         "schedule_display": .string("0 8 * * *"), "enabled": .boolean(enabled), "state": .string(state),
         "next_run_at": .null, "last_status": .null, "skills": .array([]), "script": .null, "no_agent": .boolean(false)]
    }
}

@MainActor
private final class SchedulerPerformer: WorkspaceOperationPerforming {
    struct Call { let operation: WorkspaceOperation; let payload: [String: BighelpJSONValue] }
    var owner: WorkspaceOwner?
    var allowMutations = true
    var allowSessionsRead = true
    var replaceOwnerAfterResponse = false
    var capabilities: WorkspaceCapabilities {
        var values: [WorkspaceCapability: WorkspaceAvailability] = allowMutations
            ? [.schedulesRead: .available, .schedulesEdit: .available, .schedulesRun: .available]
            : [:]
        if allowSessionsRead {
            values[.sessionsRead] = .available
        }
        return .init(owner: owner, values: values)
    }
    var calls: [Call] = []
    var responses: [WorkspaceOperation: [Result<[String: BighelpJSONValue], WorkspaceClientError>]] = [:]

    init() throws {
        owner = .init(authority: try .fixture(id: "scheduler-test"), authenticationGeneration: UUID(), connectionGeneration: UUID())
    }

    func perform(_ operation: WorkspaceOperation, payload: [String: BighelpJSONValue], owner: WorkspaceOwner) async throws -> [String: BighelpJSONValue] {
        calls.append(.init(operation: operation, payload: payload))
        guard let response = responses[operation]?.first else { throw WorkspaceClientError.invalidResponse }
        responses[operation]?.removeFirst()
        if replaceOwnerAfterResponse {
            self.owner = .init(authority: owner.authority, authenticationGeneration: UUID(), connectionGeneration: UUID())
        }
        return try response.get()
    }
}

/// Answers Hermes' cron REST routes with one saved response.
@MainActor
private final class CronHTTP: DirectHermesAuthenticatedHTTP {
    private let response: BighelpJSONValue
    private(set) var paths: [String] = []

    init(_ response: BighelpJSONValue) { self.response = response }

    func request(_ request: DirectHermesHTTPRequest) async throws -> BighelpJSONValue {
        paths.append(request.path)
        return response
    }
}
