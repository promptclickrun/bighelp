import Foundation

@MainActor
final class ScheduledTasksFixtureClient: ScheduledTasksClient {
    private var tasks: [ScheduledTask]
    private var runsByTask: [ScheduledTaskIdentity: [ScheduledTaskRun]]
    private var runResultsByKey: [ScheduledTaskRunIdentity: ScheduledTaskRunResult]
    private let now: Date
    var naturalLanguageFailure = false
    private(set) var lastMutation: ScheduledTaskMutation?

    init(
        tasks: [ScheduledTask] = ScheduledTasksFixtureClient.defaultTasks,
        runsByTask: [ScheduledTaskIdentity: [ScheduledTaskRun]] = ScheduledTasksFixtureClient.defaultRunsByTask,
        runResultsByKey: [ScheduledTaskRunIdentity: ScheduledTaskRunResult] = ScheduledTasksFixtureClient.defaultRunResultsByKey,
        now: Date = .now
    ) {
        self.tasks = tasks
        self.runsByTask = runsByTask
        self.runResultsByKey = runResultsByKey
        self.now = now
    }

    func list(agentID: String?) async throws -> [ScheduledTask] {
        if let agentID {
            return tasks.filter { $0.agentID == agentID }
        }
        return tasks
    }

    func detail(id: String, agentID: String) async throws -> ScheduledTask {
        guard let task = tasks.first(where: { $0.id == id && $0.agentID == agentID }) else {
            throw ScheduledTasksError.taskNotFound
        }
        return task
    }

    func runs(id: String, agentID: String, limit: Int) async throws -> [ScheduledTaskRun] {
        let key = ScheduledTaskIdentity(profileID: agentID, jobID: id)
        return Array((runsByTask[key] ?? []).prefix(limit))
    }

    func runResult(sessionID: String, agentID: String) async throws -> ScheduledTaskRunResult {
        let key = ScheduledTaskRunIdentity(profileID: agentID, runID: sessionID)
        guard let result = runResultsByKey[key] else {
            throw ScheduledTaskRunLoadError.unavailable
        }
        return result
    }

    func deliveryTargets() async throws -> [ScheduledTaskDeliveryTarget] {
        [
            .local,
            ScheduledTaskDeliveryTarget(id: "loopdy", name: "Bighelp", homeTargetSet: true),
            ScheduledTaskDeliveryTarget(id: "slack", name: "Slack", homeTargetSet: false),
        ]
    }

    func create(_ draft: ScheduledTaskDraft) async throws -> ScheduledTask {
        guard !draft.agentID.isEmpty else { throw ScheduledTasksError.agentRequired }
        if case .naturalLanguage = draft.schedule, naturalLanguageFailure {
            throw ScheduledTasksError.unrecognizedDescription
        }
        let task = ScheduledTask(
            id: UUID().uuidString,
            agentID: draft.agentID,
            name: draft.name,
            instructions: draft.instructions,
            schedule: draft.schedule,
            deliveryTarget: draft.deliveryTarget,
            scheduleDescription: try ScheduleRequestBuilder.request(for: draft.schedule),
            nextRun: try? ScheduleRequestBuilder.nextRun(for: draft.schedule, after: now),
            status: .active,
            lastResult: nil
        )
        tasks.append(task)
        lastMutation = ScheduledTaskMutation(id: task.id, agentID: task.agentID)
        return task
    }

    func update(id: String, agentID: String, changes: ScheduledTaskChanges) async throws -> ScheduledTask {
        guard let index = tasks.firstIndex(where: { $0.id == id && $0.agentID == agentID }) else {
            throw ScheduledTasksError.taskNotFound
        }
        if case .naturalLanguage = changes.schedule, naturalLanguageFailure {
            throw ScheduledTasksError.unrecognizedDescription
        }
        tasks[index].name = changes.name
        tasks[index].instructions = changes.instructions
        tasks[index].schedule = changes.schedule
        tasks[index].deliveryTarget = changes.deliveryTarget
        tasks[index].scheduleDescription = try ScheduleRequestBuilder.request(for: changes.schedule)
        tasks[index].nextRun = try? ScheduleRequestBuilder.nextRun(for: changes.schedule, after: now)
        lastMutation = ScheduledTaskMutation(id: id, agentID: agentID)
        return tasks[index]
    }

    func setPaused(_ paused: Bool, id: String, agentID: String) async throws -> ScheduledTask {
        guard let index = tasks.firstIndex(where: { $0.id == id && $0.agentID == agentID }) else {
            throw ScheduledTasksError.taskNotFound
        }
        tasks[index].status = paused ? .paused : .active
        lastMutation = ScheduledTaskMutation(id: id, agentID: agentID)
        return tasks[index]
    }

    func runNow(id: String, agentID: String) async throws -> ScheduledTask {
        guard let index = tasks.firstIndex(where: { $0.id == id && $0.agentID == agentID }) else {
            throw ScheduledTasksError.taskNotFound
        }
        tasks[index].lastResult = "Ran just now"
        if case .once = tasks[index].schedule {
            tasks[index].status = .completed
            tasks[index].nextRun = nil
        } else {
            tasks[index].status = .active
        }
        lastMutation = ScheduledTaskMutation(id: id, agentID: agentID)
        return tasks[index]
    }

    func delete(id: String, agentID: String) async throws {
        guard let index = tasks.firstIndex(where: { $0.id == id && $0.agentID == agentID }) else {
            throw ScheduledTasksError.taskNotFound
        }
        tasks.remove(at: index)
        lastMutation = ScheduledTaskMutation(id: id, agentID: agentID)
    }

    static let defaultTasks: [ScheduledTask] = [
        .fixture(
            id: "task-finance-brief",
            agentID: "finance",
            name: "Morning market brief",
            instructions: "Summarize relevant market movement and today’s priorities.",
            nextRun: Date(timeIntervalSinceReferenceDate: 900_000_000),
            lastResult: "Completed yesterday"
        ),
        .fixture(
            id: "task-travel-watch",
            agentID: "travel",
            name: "Trip check-in",
            instructions: "Review upcoming itinerary changes.",
            schedule: .weekly(
                day: .friday,
                time: DateComponents(hour: 15, minute: 0),
                timeZoneID: "America/Chicago"
            ),
            isPaused: true,
            nextRun: Date(timeIntervalSinceReferenceDate: 900_200_000)
        )
    ]

    static let latestFinanceRunID = "cron_task-finance-brief_1744876800"
    static let olderFinanceRunID = "cron_task-finance-brief_1744790400"

    static let defaultRunsByTask: [ScheduledTaskIdentity: [ScheduledTaskRun]] = [
        .init(profileID: "finance", jobID: "task-finance-brief"): [
            ScheduledTaskRun(
                id: latestFinanceRunID,
                agentID: "finance",
                title: "Morning market brief — Apr 17",
                preview: "S&P 500 futures +0.4%, 10Y yield 4.21%, two earnings watch items.",
                startedAt: Date(timeIntervalSinceReferenceDate: 899_913_600),
                lastActiveAt: Date(timeIntervalSinceReferenceDate: 899_913_642),
                endedAt: Date(timeIntervalSinceReferenceDate: 899_913_642),
                isActive: false,
                isArchived: false,
                model: "claude-sonnet-4",
                messageCount: 3,
                toolCallCount: 1
            ),
            ScheduledTaskRun(
                id: olderFinanceRunID,
                agentID: "finance",
                title: "Morning market brief — Apr 16",
                preview: "S&P 500 closed flat (-0.1%), CPI print came in at 2.8% YoY.",
                startedAt: Date(timeIntervalSinceReferenceDate: 899_827_200),
                lastActiveAt: Date(timeIntervalSinceReferenceDate: 899_827_235),
                endedAt: Date(timeIntervalSinceReferenceDate: 899_827_235),
                isActive: false,
                isArchived: false,
                model: "claude-sonnet-4",
                messageCount: 3,
                toolCallCount: 1
            ),
        ]
    ]

    static let defaultRunResultsByKey: [ScheduledTaskRunIdentity: ScheduledTaskRunResult] = [
        .init(profileID: "finance", runID: latestFinanceRunID): ScheduledTaskRunResult(
            runID: latestFinanceRunID,
            agentID: "finance",
            title: "Morning market brief — Apr 17",
            status: .completed,
            startedAt: Date(timeIntervalSinceReferenceDate: 899_913_600),
            completedAt: Date(timeIntervalSinceReferenceDate: 899_913_642),
            model: "claude-sonnet-4",
            output: """
            ## Market Snapshot (Apr 17)

            - **S&P 500 futures:** +0.4% ahead of the open
            - **10Y Treasury yield:** 4.21% (-3 bps)
            - **Gold:** $3,315/oz (+0.6%)

            ### Today’s Priorities
            1. Review Q1 bank earnings commentary before 10:00 AM.
            2. Rebalance short-duration Treasury ladder before Friday settlement.
            """,
            prompt: "Summarize relevant market movement and today’s priorities.",
            messages: [
                ScheduledTaskRunMessage(
                    id: "\(latestFinanceRunID):1",
                    role: .prompt,
                    text: "Summarize relevant market movement and today’s priorities.",
                    timestamp: Date(timeIntervalSinceReferenceDate: 899_913_600),
                    hasUnsupportedContent: false
                ),
                ScheduledTaskRunMessage(
                    id: "\(latestFinanceRunID):2",
                    role: .assistant,
                    text: """
                    ## Market Snapshot (Apr 17)

                    - **S&P 500 futures:** +0.4% ahead of the open
                    - **10Y Treasury yield:** 4.21% (-3 bps)
                    - **Gold:** $3,315/oz (+0.6%)

                    ### Today’s Priorities
                    1. Review Q1 bank earnings commentary before 10:00 AM.
                    2. Rebalance short-duration Treasury ladder before Friday settlement.
                    """,
                    timestamp: Date(timeIntervalSinceReferenceDate: 899_913_642),
                    hasUnsupportedContent: false
                ),
            ],
            toolSteps: [
                ScheduledTaskRunToolStep(
                    id: "\(latestFinanceRunID):tool:1",
                    name: "market_snapshot",
                    arguments: "{\"symbols\":[\"ES=F\",\"^TNX\",\"GC=F\"]}",
                    result: "Fetched 3 quotes.",
                    timestamp: Date(timeIntervalSinceReferenceDate: 899_913_615)
                ),
            ],
            hasUnsupportedContent: false
        ),
        .init(profileID: "finance", runID: olderFinanceRunID): ScheduledTaskRunResult(
            runID: olderFinanceRunID,
            agentID: "finance",
            title: "Morning market brief — Apr 16",
            status: .completed,
            startedAt: Date(timeIntervalSinceReferenceDate: 899_827_200),
            completedAt: Date(timeIntervalSinceReferenceDate: 899_827_235),
            model: "claude-sonnet-4",
            output: """
            ## Market Snapshot (Apr 16)

            - **S&P 500:** Closed -0.1% after a calm afternoon session
            - **CPI Print:** 2.8% YoY, matching consensus

            ### Follow-ups from Apr 16
            - Cash sweep settled with zero pending actions.
            """,
            prompt: "Summarize relevant market movement and today’s priorities.",
            messages: [
                ScheduledTaskRunMessage(
                    id: "\(olderFinanceRunID):1",
                    role: .prompt,
                    text: "Summarize relevant market movement and today’s priorities.",
                    timestamp: Date(timeIntervalSinceReferenceDate: 899_827_200),
                    hasUnsupportedContent: false
                ),
                ScheduledTaskRunMessage(
                    id: "\(olderFinanceRunID):2",
                    role: .assistant,
                    text: """
                    ## Market Snapshot (Apr 16)

                    - **S&P 500:** Closed -0.1% after a calm afternoon session
                    - **CPI Print:** 2.8% YoY, matching consensus

                    ### Follow-ups from Apr 16
                    - Cash sweep settled with zero pending actions.
                    """,
                    timestamp: Date(timeIntervalSinceReferenceDate: 899_827_235),
                    hasUnsupportedContent: false
                ),
            ],
            toolSteps: [],
            hasUnsupportedContent: false
        ),
    ]
}
