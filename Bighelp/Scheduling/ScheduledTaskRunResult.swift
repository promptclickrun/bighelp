import Foundation

enum ScheduledTaskRunStatus: String, Equatable, Hashable, Sendable {
    case completed
    case failed
    case running
    case stopped
    case unknown

    var title: String {
        switch self {
        case .completed: "Completed"
        case .failed: "Failed"
        case .running: "Running"
        case .stopped: "Stopped"
        case .unknown: "Finished"
        }
    }

    var systemImage: String {
        switch self {
        case .completed: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .running: "bolt.circle.fill"
        case .stopped: "stop.circle.fill"
        case .unknown: "clock.fill"
        }
    }
}

struct ScheduledTaskRunToolStep: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let arguments: String?
    let result: String?
    let timestamp: Date?
}

struct ScheduledTaskRunMessage: Identifiable, Equatable, Sendable {
    enum Role: String, Equatable, Sendable {
        case prompt
        case assistant
        case system
    }

    let id: String
    let role: Role
    let text: String
    let timestamp: Date?
    let hasUnsupportedContent: Bool
}

struct ScheduledTaskRunResult: Equatable, Sendable {
    let runID: String
    let agentID: String
    /// Task identifier reported by Hermes metadata (when present), useful for runs whose ID
    /// does not encode the cron job ID (such as `local-...` manual runs).
    let taskID: String?
    let title: String?
    let status: ScheduledTaskRunStatus
    let startedAt: Date?
    let completedAt: Date?
    let model: String?
    /// Primary formatted result produced by this run (full assistant output or script preview).
    let output: String?
    /// True when the host only stores a shortened/flattened preview (such as script-only
    /// `cron_output:` runs) rather than a full session transcript.
    let isPartialOutput: Bool
    /// Instructions or prompt sent to start this run, when recorded in the session history.
    let prompt: String?
    /// Full visible message transcript in chronological order.
    let messages: [ScheduledTaskRunMessage]
    /// Tool invocations recorded during this run.
    let toolSteps: [ScheduledTaskRunToolStep]
    let hasUnsupportedContent: Bool

    init(
        runID: String,
        agentID: String,
        taskID: String? = nil,
        title: String?,
        status: ScheduledTaskRunStatus,
        startedAt: Date?,
        completedAt: Date?,
        model: String?,
        output: String?,
        isPartialOutput: Bool = false,
        prompt: String?,
        messages: [ScheduledTaskRunMessage],
        toolSteps: [ScheduledTaskRunToolStep],
        hasUnsupportedContent: Bool
    ) {
        self.runID = runID
        self.agentID = agentID
        self.taskID = taskID
        self.title = title
        self.status = status
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.model = model
        self.output = output
        self.isPartialOutput = isPartialOutput
        self.prompt = prompt
        self.messages = messages
        self.toolSteps = toolSteps
        self.hasUnsupportedContent = hasUnsupportedContent
    }

    /// Earlier non-empty assistant messages besides the final primary output, if any.
    var intermediateAssistantMessages: [ScheduledTaskRunMessage] {
        let assistantMessages = messages.filter {
            $0.role == .assistant && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard assistantMessages.count > 1 else { return [] }
        return Array(assistantMessages.dropLast())
    }

    var hasCollapsibleDetails: Bool {
        let hasPrompt = prompt.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        return hasPrompt || !intermediateAssistantMessages.isEmpty || !toolSteps.isEmpty
    }

    static func scriptOutput(from run: ScheduledTaskRun) -> ScheduledTaskRunResult {
        let status: ScheduledTaskRunStatus = run.isActive ? .running : (run.endedAt == nil ? .stopped : .unknown)
        let text = run.preview?.trimmingCharacters(in: .whitespacesAndNewlines)
        let output = (text?.isEmpty == false) ? run.preview : nil
        return ScheduledTaskRunResult(
            runID: run.id,
            agentID: run.agentID,
            taskID: nil,
            title: run.title,
            status: status,
            startedAt: run.startedAt,
            completedAt: run.endedAt ?? run.lastActiveAt,
            model: run.model,
            output: output,
            isPartialOutput: true,
            prompt: nil,
            messages: output.map {
                [ScheduledTaskRunMessage(
                    id: "\(run.id):script-output",
                    role: .assistant,
                    text: $0,
                    timestamp: run.endedAt ?? run.lastActiveAt,
                    hasUnsupportedContent: false
                )]
            } ?? [],
            toolSteps: [],
            hasUnsupportedContent: false
        )
    }

    /// Projects a Hermes session detail payload and ordered history rows into a read-only run result.
    static func project(
        sessionID: String,
        agentID: String,
        detail: [String: BighelpJSONValue]?,
        rows: [DirectHermesHistoryRow]
    ) throws -> ScheduledTaskRunResult {
        let source = detail?["source"]?.string ?? "cron"
        let projection = try DirectHermesHistoryProjection(
            rows: rows,
            appID: sessionID,
            profileID: agentID,
            source: source,
            sourceOrderBase: 0
        )

        let taskID = (try? WorkspaceManagementDecoder.optionalText(detail?["cron_job_id"], maximum: 240))
            ?? (try? WorkspaceManagementDecoder.optionalText(detail?["job_id"], maximum: 240))
        let title = try? WorkspaceManagementDecoder.optionalText(detail?["title"], maximum: 240)
        let model = try? WorkspaceManagementDecoder.optionalText(detail?["model"], maximum: 512)
        let startedAt = (try? DirectHermesScheduledTaskCodec.date(detail?["started_at"]))
            ?? rows.compactMap(\.timestamp).first
        let endedAt = try? DirectHermesScheduledTaskCodec.date(detail?["ended_at"])
        let lastActiveAt = try? DirectHermesScheduledTaskCodec.date(detail?["last_active"])
        let isActive = detail?["is_active"]?.boolean ?? false
        let detailStatus = detail?["status"]?.string?.lowercased()
        let detailHasError = detail?["error"]?.string?
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false

        let messages: [ScheduledTaskRunMessage] = projection.messages.compactMap { item -> ScheduledTaskRunMessage? in
            guard case .message(let text) = item.content else { return nil }
            let role: ScheduledTaskRunMessage.Role = switch item.role {
            case .human: .prompt
            case .assistant:
                item.sender.kind == .system ? .system : .assistant
            }
            return ScheduledTaskRunMessage(
                id: item.id,
                role: role,
                text: text,
                timestamp: item.metadata.timestamp,
                hasUnsupportedContent: item.metadata.freshness != nil
            )
        }

        // Preserve host `display_content` redaction on tool results even in Nerd Mode: never
        // fall back to raw `content` when the host supplied a redacted `display_content`.
        let rowsByID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let toolSteps: [ScheduledTaskRunToolStep] = try projection.tools.map { tool in
            let displayResult: String? = try tool.resultRowID.flatMap { rowID in
                guard let row = rowsByID[rowID] else { return nil }
                return try DirectHermesHistoryRow.literalText(row.displayContent ?? row.content)
            } ?? tool.result
            return ScheduledTaskRunToolStep(
                id: tool.id,
                name: tool.name ?? "Tool",
                arguments: tool.arguments,
                result: displayResult,
                timestamp: tool.timestamp
            )
        }

        // Prefer the final visible non-empty assistant response as the primary run result.
        let assistantRowsWithoutToolCalls = rows.filter {
            $0.isVisible
                && $0.role == "assistant"
                && $0.toolCalls.isEmpty
                && !ChatSilentReply.isMarker($0.text)
                && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let assistantMessages = messages.filter {
            $0.role == .assistant && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let output = assistantRowsWithoutToolCalls.last?.text ?? assistantMessages.last?.text
        let prompt = messages.first(where: {
            $0.role == .prompt && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        })?.text
        let completedAt = endedAt ?? messages.last?.timestamp ?? lastActiveAt ?? startedAt
        let status: ScheduledTaskRunStatus
        if isActive {
            status = .running
        } else if detailStatus == "failed" || detailStatus == "error" || detailHasError {
            status = .failed
        } else if detailStatus == "completed" || detailStatus == "ok" || detailStatus == "success" || detailStatus == "succeeded" {
            status = .completed
        } else if detailStatus == "stopped" || detailStatus == "cancelled" || detailStatus == "canceled" {
            status = .stopped
        } else {
            // Hermes session detail does not guarantee success vs failure unless `status` or
            // `error` is present; show neutral `.unknown` ("Finished") unless a verified alert
            // supplies an authoritative status hint.
            status = .unknown
        }

        return ScheduledTaskRunResult(
            runID: sessionID,
            agentID: agentID,
            taskID: taskID,
            title: title,
            status: status,
            startedAt: startedAt,
            completedAt: completedAt,
            model: model,
            output: output,
            isPartialOutput: false,
            prompt: prompt,
            messages: messages,
            toolSteps: toolSteps,
            hasUnsupportedContent: !projection.unsupportedContentRowIDs.isEmpty
        )
    }
}

enum ScheduledTaskRunLoadError: Error, Equatable, LocalizedError {
    case unavailable

    var errorDescription: String? {
        switch self {
        case .unavailable:
            "This run's result is no longer available."
        }
    }
}

enum ScheduledTaskRunLoadState: Equatable, Sendable {
    case idle
    case loading
    case loaded
    case unavailable(String)
    case failed(String)
}

/// Identifies a specific scheduled task run (or an unavailable-run fallback) to display.
struct ScheduledTaskRunRoute: Hashable, Equatable, Sendable {
    let runID: String?
    let agentID: String
    let taskID: String?
    let taskNameHint: String?
    let agentNameHint: String?
    let occurredAtHint: Date?
    let statusHint: ScheduledTaskRunStatus?
    /// Verified summary text carried by the managed event detail, kept as a fallback if the full
    /// session transcript was removed from the host.
    let fallbackPreview: String?
    /// App session ID of the chat where the scheduled job was created, when known.
    let originChatSessionID: String?
    let unavailableReason: String?
    /// True when opened from a notification so the user can jump to the task definition in one tap.
    /// False when opened from `ScheduledTaskDetailView` where Back already returns to the task.
    let showsTaskLink: Bool

    init(
        runID: String?,
        agentID: String,
        taskID: String? = nil,
        taskNameHint: String? = nil,
        agentNameHint: String? = nil,
        occurredAtHint: Date? = nil,
        statusHint: ScheduledTaskRunStatus? = nil,
        fallbackPreview: String? = nil,
        originChatSessionID: String? = nil,
        unavailableReason: String? = nil,
        showsTaskLink: Bool = true
    ) {
        self.runID = runID
        self.agentID = agentID
        self.taskID = taskID
        self.taskNameHint = taskNameHint
        self.agentNameHint = agentNameHint
        self.occurredAtHint = occurredAtHint
        self.statusHint = statusHint
        self.fallbackPreview = fallbackPreview
        self.originChatSessionID = originChatSessionID
        self.unavailableReason = unavailableReason
        self.showsTaskLink = showsTaskLink
    }
}
