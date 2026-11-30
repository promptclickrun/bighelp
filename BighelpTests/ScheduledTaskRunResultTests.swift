import Foundation
import Testing
@testable import Bighelp

@MainActor
struct ScheduledTaskRunResultTests {
    @Test func projectsFullMarkdownOutputPromptAndToolSteps() throws {
        let rows: [DirectHermesHistoryRow] = [
            try DirectHermesHistoryRow(.object([
                "id": .integer(1),
                "session_id": .string("cron_job-1_1744876800"),
                "role": .string("user"),
                "content": .string("Summarize today's release blockers."),
                "timestamp": .number(1_744_876_800),
            ]), sessionID: "cron_job-1_1744876800"),
            try DirectHermesHistoryRow(.object([
                "id": .integer(2),
                "session_id": .string("cron_job-1_1744876800"),
                "role": .string("assistant"),
                "content": .string("Checking open pull requests."),
                "tool_calls": .array([
                    .object([
                        "id": .string("call_1"),
                        "function": .object([
                            "name": .string("list_prs"),
                            "arguments": .string("{\"state\":\"open\"}"),
                        ]),
                    ]),
                ]),
                "timestamp": .number(1_744_876_805),
            ]), sessionID: "cron_job-1_1744876800"),
            try DirectHermesHistoryRow(.object([
                "id": .integer(3),
                "session_id": .string("cron_job-1_1744876800"),
                "role": .string("tool"),
                "tool_call_id": .string("call_1"),
                "tool_name": .string("list_prs"),
                "content": .string("2 open PRs"),
                "timestamp": .number(1_744_876_810),
            ]), sessionID: "cron_job-1_1744876800"),
            try DirectHermesHistoryRow(.object([
                "id": .integer(4),
                "session_id": .string("cron_job-1_1744876800"),
                "role": .string("assistant"),
                "content": .string("## Release Blockers\n\n- **PR #42:** Waiting on CI\n- **PR #43:** Ready to merge"),
                "timestamp": .number(1_744_876_820),
            ]), sessionID: "cron_job-1_1744876800"),
        ]
        let detail: [String: BighelpJSONValue] = [
            "id": .string("cron_job-1_1744876800"),
            "profile": .string("engineering"),
            "cron_job_id": .string("job-1"),
            "source": .string("cron"),
            "title": .string("Release blocker scan"),
            "model": .string("claude-sonnet-4"),
            "status": .string("ok"),
            "started_at": .number(1_744_876_800),
            "ended_at": .number(1_744_876_820),
            "is_active": .boolean(false),
        ]

        let result = try ScheduledTaskRunResult.project(
            sessionID: "cron_job-1_1744876800",
            agentID: "engineering",
            detail: detail,
            rows: rows
        )

        #expect(result.runID == "cron_job-1_1744876800")
        #expect(result.agentID == "engineering")
        #expect(result.taskID == "job-1")
        #expect(result.status == .completed)
        #expect(!result.isPartialOutput)
        #expect(result.model == "claude-sonnet-4")
        #expect(result.prompt == "Summarize today's release blockers.")
        #expect(result.output == "## Release Blockers\n\n- **PR #42:** Waiting on CI\n- **PR #43:** Ready to merge")
        #expect(result.toolSteps.count == 1)
        #expect(result.toolSteps[0].name == "list_prs")
        #expect(result.toolSteps[0].result == "2 open PRs")
        #expect(result.hasCollapsibleDetails)
    }

    @Test func toolStepPreservesHostDisplayContentRedaction() throws {
        let rows: [DirectHermesHistoryRow] = [
            try DirectHermesHistoryRow(.object([
                "id": .integer(1),
                "session_id": .string("cron_job-1_1744876800"),
                "role": .string("assistant"),
                "content": .string(""),
                "tool_calls": .array([
                    .object([
                        "id": .string("call_secret"),
                        "function": .object([
                            "name": .string("fetch_secret"),
                            "arguments": .string("{}"),
                        ]),
                    ]),
                ]),
                "timestamp": .number(1_744_876_805),
            ]), sessionID: "cron_job-1_1744876800"),
            try DirectHermesHistoryRow(.object([
                "id": .integer(2),
                "session_id": .string("cron_job-1_1744876800"),
                "role": .string("tool"),
                "tool_call_id": .string("call_secret"),
                "tool_name": .string("fetch_secret"),
                "content": .string("TOP_SECRET_API_KEY_12345"),
                "display_content": .string("[redacted by host]"),
                "timestamp": .number(1_744_876_810),
            ]), sessionID: "cron_job-1_1744876800"),
            try DirectHermesHistoryRow(.object([
                "id": .integer(3),
                "session_id": .string("cron_job-1_1744876800"),
                "role": .string("assistant"),
                "content": .string("Done."),
                "timestamp": .number(1_744_876_820),
            ]), sessionID: "cron_job-1_1744876800"),
        ]
        let result = try ScheduledTaskRunResult.project(
            sessionID: "cron_job-1_1744876800",
            agentID: "engineering",
            detail: ["id": .string("cron_job-1_1744876800"), "status": .string("failed")],
            rows: rows
        )
        #expect(result.status == .failed)
        #expect(result.toolSteps.count == 1)
        #expect(result.toolSteps[0].result == "[redacted by host]")
    }

    @Test func scriptOutputRunProjectsPreviewDirectly() {
        let run = ScheduledTaskRun(
            id: "cron_output:job-1:1744876800",
            agentID: "ops",
            title: "Disk check",
            preview: "/dev/disk1s1 42% used",
            startedAt: Date(timeIntervalSince1970: 1_744_876_800),
            lastActiveAt: Date(timeIntervalSince1970: 1_744_876_802),
            endedAt: Date(timeIntervalSince1970: 1_744_876_802),
            isActive: false,
            isArchived: false,
            model: nil,
            messageCount: 1,
            toolCallCount: 0
        )

        let result = ScheduledTaskRunResult.scriptOutput(from: run)
        #expect(result.runID == run.id)
        #expect(result.status == .unknown)
        #expect(result.isPartialOutput)
        #expect(result.output == "/dev/disk1s1 42% used")
        #expect(!result.hasCollapsibleDetails)
    }

    @Test func omittedHostStatusProjectsAsUnknownInsteadOfAssumingCompleted() throws {
        let rows: [DirectHermesHistoryRow] = [
            try DirectHermesHistoryRow(.object([
                "id": .integer(1),
                "session_id": .string("cron_job-1_1744876800"),
                "role": .string("assistant"),
                "content": .string("Task aborted halfway."),
                "timestamp": .number(1_744_876_820),
            ]), sessionID: "cron_job-1_1744876800"),
        ]
        let detail: [String: BighelpJSONValue] = [
            "id": .string("cron_job-1_1744876800"),
            "profile": .string("engineering"),
            "ended_at": .number(1_744_876_820),
            "is_active": .boolean(false),
        ]
        let result = try ScheduledTaskRunResult.project(
            sessionID: "cron_job-1_1744876800",
            agentID: "engineering",
            detail: detail,
            rows: rows
        )
        #expect(result.status == .unknown)
    }

    @Test func cloudflareAccessDenialMapsToAuthenticationRequired() {
        #expect(
            DirectHermesWorkspaceClient.workspaceError(DirectHermesError.cloudflareAccessDenied, for: .sessionDetail)
                as? WorkspaceClientError == .authenticationRequired
        )
        #expect(
            DirectHermesWorkspaceClient.workspaceError(DirectHermesError.invalidAccessCredentials, for: .sessionDetail)
                as? WorkspaceClientError == .authenticationRequired
        )
    }

    @Test func scriptOutputLookupFailureRemainsRetryableInsteadOfUnavailable() async {
        let client = RunResultStubClient()
        let store = ScheduledTasksStore(client: client, initialAgentID: "ops")
        await store.loadRunResult(
            runID: "cron_output:job-1:1744876800",
            agentID: "ops",
            knownRun: nil,
            runsLoadError: "Couldn't reach host."
        )
        #expect(store.runResultLoadState(runID: "cron_output:job-1:1744876800", agentID: "ops") == .failed("Couldn't reach host."))

        await store.loadRunResult(
            runID: "cron_output:job-1:1744876800",
            agentID: "ops",
            knownRun: nil,
            searchedRunLimit: 100
        )
        if case .unavailable(let reason) = store.runResultLoadState(runID: "cron_output:job-1:1744876800", agentID: "ops") {
            #expect(reason.contains("100"))
        } else {
            Issue.record("Expected unavailable state mentioning the 100-run window")
        }
    }

    @Test func storeEvictsCachedTranscriptWhenRemovedOrDeniedOnRefresh() async {
        let client = RunResultStubClient()
        let store = ScheduledTasksStore(client: client, initialAgentID: "finance")

        let expected = ScheduledTaskRunResult(
            runID: "cron_job-1_100",
            agentID: "finance",
            title: "Morning brief",
            status: .completed,
            startedAt: Date(timeIntervalSince1970: 100),
            completedAt: Date(timeIntervalSince1970: 120),
            model: "claude-sonnet-4",
            output: "Sensitive financial brief",
            prompt: "Summarize Q2.",
            messages: [],
            toolSteps: [],
            hasUnsupportedContent: false
        )
        client.results["finance:cron_job-1_100"] = .success(expected)
        await store.loadRunResult(runID: "cron_job-1_100", agentID: "finance")
        #expect(store.runResult(runID: "cron_job-1_100", agentID: "finance") == expected)

        // When a refresh sees the run was pruned, the cached transcript is evicted.
        client.results["finance:cron_job-1_100"] = .failure(ScheduledTaskRunLoadError.unavailable)
        await store.loadRunResult(runID: "cron_job-1_100", agentID: "finance")
        #expect(store.runResult(runID: "cron_job-1_100", agentID: "finance") == nil)
        if case .unavailable = store.runResultLoadState(runID: "cron_job-1_100", agentID: "finance") {} else {
            Issue.record("Expected unavailable state after removal")
        }

        // Reload then deny access -> cached transcript is evicted immediately.
        client.results["finance:cron_job-1_100"] = .success(expected)
        await store.loadRunResult(runID: "cron_job-1_100", agentID: "finance")
        #expect(store.runResult(runID: "cron_job-1_100", agentID: "finance") == expected)

        client.results["finance:cron_job-1_100"] = .failure(WorkspaceClientError.authenticationRequired)
        await store.loadRunResult(runID: "cron_job-1_100", agentID: "finance")
        #expect(store.runResult(runID: "cron_job-1_100", agentID: "finance") == nil)
        if case .failed = store.runResultLoadState(runID: "cron_job-1_100", agentID: "finance") {} else {
            Issue.record("Expected failed state after auth denial")
        }
    }

    @Test func storeLoadsRunResultHandlesUnavailableAndClearsOnAccountBoundary() async {
        let client = RunResultStubClient()
        let store = ScheduledTasksStore(client: client, initialAgentID: "finance")

        let expected = ScheduledTaskRunResult(
            runID: "cron_job-1_100",
            agentID: "finance",
            title: "Morning brief",
            status: .completed,
            startedAt: Date(timeIntervalSince1970: 100),
            completedAt: Date(timeIntervalSince1970: 120),
            model: "claude-sonnet-4",
            output: "Full brief text",
            prompt: "Write the brief.",
            messages: [],
            toolSteps: [],
            hasUnsupportedContent: false
        )
        client.results["finance:cron_job-1_100"] = .success(expected)
        client.results["finance:cron_job-1_missing"] = .failure(ScheduledTaskRunLoadError.unavailable)

        await store.loadRunResult(runID: "cron_job-1_100", agentID: "finance")
        #expect(store.runResult(runID: "cron_job-1_100", agentID: "finance") == expected)
        #expect(store.runResultLoadState(runID: "cron_job-1_100", agentID: "finance") == .loaded)

        await store.loadRunResult(runID: "cron_job-1_missing", agentID: "finance")
        if case .unavailable = store.runResultLoadState(runID: "cron_job-1_missing", agentID: "finance") {
            // Expected
        } else {
            Issue.record("Expected unavailable load state for missing run")
        }

        // Script-only cron output never calls the network runResult client.
        let callsBeforeScript = client.runResultCalls
        let scriptRun = ScheduledTaskRun(
            id: "cron_output:job-1:200",
            agentID: "finance",
            title: "Script run",
            preview: "ok",
            startedAt: Date(timeIntervalSince1970: 200),
            lastActiveAt: Date(timeIntervalSince1970: 201),
            endedAt: Date(timeIntervalSince1970: 201),
            isActive: false,
            isArchived: false,
            model: nil,
            messageCount: 1,
            toolCallCount: 0
        )
        await store.loadRunResult(runID: scriptRun.id, agentID: "finance", knownRun: scriptRun)
        #expect(client.runResultCalls == callsBeforeScript)
        #expect(store.runResult(runID: scriptRun.id, agentID: "finance")?.output == "ok")

        store.resetForAccountBoundary()
        #expect(store.runResult(runID: "cron_job-1_100", agentID: "finance") == nil)
        #expect(store.runResultLoadState(runID: "cron_job-1_100", agentID: "finance") == .idle)
    }

    @Test func storeEvictsCachedScriptRunsOnDeniedRunListRefreshAndOverlappingDenial() async {
        let client = RunResultStubClient()
        let task = ScheduledTask.fixture(id: "job-1", agentID: "finance", name: "Script job")
        let scriptRun = ScheduledTaskRun(
            id: "cron_output:job-1:1744876800",
            agentID: "finance",
            title: "Script run",
            preview: "Sensitive script output",
            startedAt: Date(timeIntervalSince1970: 1_744_876_800),
            lastActiveAt: Date(timeIntervalSince1970: 1_744_876_801),
            endedAt: Date(timeIntervalSince1970: 1_744_876_801),
            isActive: false,
            isArchived: false,
            model: nil,
            messageCount: 1,
            toolCallCount: 0
        )
        client.tasks = [task]
        client.runsResult = .success([scriptRun])
        let store = ScheduledTasksStore(client: client, initialAgentID: "finance")
        await store.load()
        await store.loadRuns(id: task.id, agentID: task.agentID)
        await store.loadRunResult(runID: scriptRun.id, agentID: "finance", knownRun: scriptRun)
        #expect(store.runs(for: task).count == 1)
        #expect(store.runResult(runID: scriptRun.id, agentID: "finance")?.output == "Sensitive script output")

        // Denied run-list refresh evicts both cached runs and cached cron_output results.
        client.runsResult = .failure(WorkspaceClientError.authenticationRequired)
        await store.loadRuns(id: task.id, agentID: task.agentID)
        #expect(store.runs(for: task).isEmpty)
        #expect(store.runResult(runID: scriptRun.id, agentID: "finance") == nil)

        // Even if a caller still holds a stale knownRun, a failed runsLoadError evicts & marks failed.
        await store.loadRunResult(
            runID: scriptRun.id,
            agentID: "finance",
            knownRun: scriptRun,
            runsLoadError: "Access denied"
        )
        #expect(store.runResult(runID: scriptRun.id, agentID: "finance") == nil)
        #expect(store.runResultLoadState(runID: scriptRun.id, agentID: "finance") == .failed("Access denied"))

        // Catalog load denial clears cached tasks, runs, and run results.
        client.runsResult = .success([scriptRun])
        await store.load()
        await store.loadRuns(id: task.id, agentID: task.agentID)
        await store.loadRunResult(runID: scriptRun.id, agentID: "finance", knownRun: scriptRun)
        #expect(store.tasks.count == 1)
        client.listError = WorkspaceClientError.authenticationRequired
        await store.load()
        #expect(store.tasks.isEmpty)
        #expect(store.runs(for: task).isEmpty)
        #expect(store.runResult(runID: scriptRun.id, agentID: "finance") == nil)
    }

    @Test func sharedCancellationEpochCancelsPendingScheduledOpenAndPreservesIntendedHostSwitch() {
        let center = BighelpExternalSessionOpenCenter()
        let hostA = UUID()
        let hostB = UUID()
        let epoch = center.beginScheduledManagedOpen()
        center.requestScheduledRun(
            hostID: hostB,
            profileID: "juniper",
            eventID: "evt-1",
            eventType: "scheduled.completed",
            epoch: epoch,
            switchedHost: .init(from: hostA)
        )
        #expect(center.scheduledOpenEpoch == epoch)
        #expect(center.pending != nil)

        // Scope change for the intended target host preserves the pending cross-host open & epoch.
        center.cancelPendingScheduledOpen(preservingSwitchedHost: hostB)
        #expect(center.scheduledOpenEpoch == epoch)
        #expect(center.pending != nil)

        // Switching to any other host (or unconditional cancel) cancels both pending open and epoch.
        center.cancelPendingScheduledOpen(preservingSwitchedHost: hostA)
        #expect(center.scheduledOpenEpoch != epoch)
        #expect(center.pending == nil)

        // A competing regular open also rotates the scheduled open epoch.
        let epoch2 = center.beginScheduledManagedOpen()
        center.request(profileID: "juniper", storedSessionID: "chat-1")
        #expect(center.scheduledOpenEpoch != epoch2)
    }
}

@MainActor
private final class RunResultStubClient: ScheduledTasksClient {
    var tasks: [ScheduledTask] = []
    var listError: Error?
    var results: [String: Result<ScheduledTaskRunResult, Error>] = [:]
    var runsResult: Result<[ScheduledTaskRun], Error> = .success([])
    private(set) var runResultCalls = 0

    func list(agentID: String?) async throws -> [ScheduledTask] {
        if let listError { throw listError }
        return tasks
    }
    func runs(id: String, agentID: String, limit: Int) async throws -> [ScheduledTaskRun] {
        try runsResult.get()
    }
    func runResult(sessionID: String, agentID: String) async throws -> ScheduledTaskRunResult {
        runResultCalls += 1
        guard let entry = results["\(agentID):\(sessionID)"] else {
            throw ScheduledTaskRunLoadError.unavailable
        }
        return try entry.get()
    }
    func create(_ draft: ScheduledTaskDraft) async throws -> ScheduledTask { throw ScheduledTasksError.taskNotFound }
    func update(id: String, agentID: String, changes: ScheduledTaskChanges) async throws -> ScheduledTask { throw ScheduledTasksError.taskNotFound }
    func setPaused(_ paused: Bool, id: String, agentID: String) async throws -> ScheduledTask { throw ScheduledTasksError.taskNotFound }
    func runNow(id: String, agentID: String) async throws -> ScheduledTask { throw ScheduledTasksError.taskNotFound }
    func delete(id: String, agentID: String) async throws { throw ScheduledTasksError.taskNotFound }
}
