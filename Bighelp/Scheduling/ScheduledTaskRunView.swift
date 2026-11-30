import SwiftUI
import UIKit

@MainActor
struct ScheduledTaskRunView: View {
    @State private var store: ScheduledTasksStore
    @State private var isDetailsExpanded = false
    @State private var didCopyOutput = false
    @Environment(\.nerdModeEnabled) private var nerdModeEnabled
    let route: ScheduledTaskRunRoute
    let agents: AgentDirectoryStore
    let hostName: String?
    let onOpenTask: ((ScheduledTask) -> Void)?
    let onOpenScheduledTasks: (() -> Void)?
    let onOpenOriginChat: ((String) -> Void)?

    init(
        store: ScheduledTasksStore,
        route: ScheduledTaskRunRoute,
        agents: AgentDirectoryStore,
        hostName: String? = nil,
        onOpenTask: ((ScheduledTask) -> Void)? = nil,
        onOpenScheduledTasks: (() -> Void)? = nil,
        onOpenOriginChat: ((String) -> Void)? = nil
    ) {
        _store = State(initialValue: store)
        self.route = route
        self.agents = agents
        self.hostName = hostName
        self.onOpenTask = onOpenTask
        self.onOpenScheduledTasks = onOpenScheduledTasks
        self.onOpenOriginChat = onOpenOriginChat
    }

    var body: some View {
        List {
            headerSection
            primaryResultSection
            if let result, result.hasCollapsibleDetails {
                detailsSection(result)
            }
            if nerdModeEnabled {
                technicalSection
            }
            linksSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(theme.canvas.ignoresSafeArea())
        .navigationTitle("Run Result")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if route.showsTaskLink, let task = resolvedTask, let onOpenTask {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("View task") { onOpenTask(task) }
                        .accessibilityIdentifier("scheduled-task.run-result.toolbar.view-task")
                }
            }
        }
        .task(id: loadKey) {
            await load()
        }
        .bighelpRefreshable {
            await load()
        }
        .accessibilityIdentifier("scheduled-task.run-result.\(route.runID ?? "unavailable")")
    }

    // MARK: - Derived state

    private var loadKey: String {
        "\(route.agentID):\(route.runID ?? "none"):\(route.taskID ?? "none")"
    }

    private var resolvedTask: ScheduledTask? {
        if let authoritativeTaskID = result?.taskID {
            return store.task(id: authoritativeTaskID, agentID: route.agentID)
        }
        if let taskID = route.taskID,
           let task = store.task(id: taskID, agentID: route.agentID) {
            return task
        }
        if let runID = route.runID {
            return BighelpScheduledAlertLinks.task(
                forCronRunID: runID,
                profileID: route.agentID,
                in: store.tasks
            )
        }
        return nil
    }

    private var knownRun: ScheduledTaskRun? {
        guard let runID = route.runID else { return nil }
        return store.cachedRun(runID: runID, agentID: route.agentID, taskID: resolvedTask?.id ?? route.taskID)
    }

    /// Cached transcript, gated off when the run is authoritatively unavailable so removed or
    /// denied transcripts cannot remain visible or shareable.
    private var result: ScheduledTaskRunResult? {
        if case .unavailable = loadState { return nil }
        guard let runID = route.runID else { return nil }
        return store.runResult(runID: runID, agentID: route.agentID)
    }

    private var loadState: ScheduledTaskRunLoadState {
        guard let runID = route.runID else {
            return .unavailable(route.unavailableReason ?? "This run's result is no longer available.")
        }
        return store.runResultLoadState(runID: runID, agentID: route.agentID)
    }

    private var profile: AgentProfile? {
        agents.profiles.first(where: { $0.id.utf8.elementsEqual(route.agentID.utf8) })
    }

    private var taskTitle: String {
        if let task = resolvedTask { return task.displayName }
        if let hint = route.taskNameHint, !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return hint
        }
        if let title = result?.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return title
        }
        return "Scheduled task"
    }

    private var agentSubtitle: String {
        let botName = profile?.name ?? route.agentNameHint ?? (route.agentID.isEmpty ? "Scheduled task" : route.agentID)
        if let hostName, !hostName.isEmpty {
            return "\(botName) · \(hostName)"
        }
        return botName
    }

    private var effectiveStatus: ScheduledTaskRunStatus {
        if let result {
            if result.status == .running { return .running }
            // Preserve an authoritative failure status from a verified `scheduled.failed`
            // notification even after the session transcript loads.
            if result.status == .failed || route.statusHint == .failed {
                return .failed
            }
            if result.status == .completed { return .completed }
            if let hint = route.statusHint, hint != .unknown { return hint }
            return result.status
        }
        if let hint = route.statusHint { return hint }
        if let knownRun {
            return knownRun.isActive ? .running : (knownRun.endedAt == nil ? .stopped : .unknown)
        }
        return .unknown
    }

    private var displayTimestamp: Date? {
        result?.completedAt ?? result?.startedAt ?? route.occurredAtHint ?? knownRun?.lastActiveAt ?? knownRun?.startedAt
    }

    private var avatarState: AgentLiveState {
        switch effectiveStatus {
        case .running: .thinking
        case .failed: .nudge
        case .completed: .happy
        case .stopped, .unknown: .idle
        }
    }

    /// Verified summary text from the host notification event itself (never from unverified hints).
    private var verifiedNotificationPreview: String? {
        if let preview = route.fallbackPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
            return route.fallbackPreview
        }
        return nil
    }

    private var fallbackPreviewText: String? {
        if let verifiedNotificationPreview { return verifiedNotificationPreview }
        if case .unavailable = loadState { return nil }
        if let preview = knownRun?.preview?.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
            return knownRun?.preview
        }
        return nil
    }

    // MARK: - Sections

    private var headerSection: some View {
        Section {
            VStack(spacing: BighelpTokens.space12) {
                AvatarView(
                    stableID: profile?.id ?? "scheduled-run-\(route.agentID)",
                    displayName: profile?.name ?? route.agentNameHint ?? "Scheduled task",
                    imageURL: profile.flatMap(agents.avatarURL(for:)),
                    size: 64,
                    state: avatarState
                )
                .accessibilityHidden(true)

                VStack(spacing: BighelpTokens.space4) {
                    Text(taskTitle)
                        .bighelpFont(.screenTitle)
                        .foregroundStyle(theme.primaryText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(agentSubtitle)
                        .bighelpFont(.label)
                        .foregroundStyle(theme.secondaryText)
                        .multilineTextAlignment(.center)

                    HStack(spacing: BighelpTokens.space8) {
                        statusBadge(effectiveStatus)
                        if let displayTimestamp {
                            Text(displayTimestamp.formatted(date: .abbreviated, time: .shortened))
                                .bighelpFont(.metadata)
                                .foregroundStyle(theme.tertiaryText)
                        }
                    }
                    .padding(.top, 2)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("scheduled-task.run-result.header")
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, BighelpTokens.space8)
            .listRowBackground(Color.clear)
            .listRowInsets(.init(top: BighelpTokens.space4, leading: BighelpTokens.space16, bottom: BighelpTokens.space4, trailing: BighelpTokens.space16))
        }
    }

    @ViewBuilder
    private var primaryResultSection: some View {
        Section {
            switch loadState {
            case .idle, .loading where result == nil:
                HStack(spacing: BighelpTokens.space12) {
                    ProgressView()
                    Text("Loading run result…")
                        .bighelpFont(.body)
                        .foregroundStyle(theme.secondaryText)
                }
                .frame(maxWidth: .infinity, minHeight: BighelpTokens.hitTarget, alignment: .leading)
                .accessibilityIdentifier("scheduled-task.run-result.loading")

            case .unavailable(let reason):
                unavailableContent(reason: reason)

            case .failed(let message) where result == nil:
                VStack(alignment: .leading, spacing: BighelpTokens.space12) {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .bighelpFont(.body)
                        .foregroundStyle(theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                    if let verifiedNotificationPreview {
                        VStack(alignment: .leading, spacing: BighelpTokens.space4) {
                            Text("Notification summary")
                                .bighelpFont(.metadata)
                                .foregroundStyle(theme.secondaryText)
                            MarkdownMessageView(document: MarkdownDocument(verifiedNotificationPreview))
                        }
                    }
                    Button("Retry") {
                        Task { await load() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(theme.action)
                    .frame(minHeight: BighelpTokens.hitTarget)
                    .accessibilityIdentifier("scheduled-task.run-result.retry")
                }
                .padding(.vertical, BighelpTokens.space4)
                .accessibilityIdentifier("scheduled-task.run-result.error")

            default:
                if let output = result?.output, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(alignment: .leading, spacing: BighelpTokens.space12) {
                        if result?.isPartialOutput == true {
                            Label("Script run summary — Hermes stores a shortened preview here; check your computer for full output.", systemImage: "doc.text.magnifyingglass")
                                .bighelpFont(.metadata)
                                .foregroundStyle(theme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("scheduled-task.run-result.partial-note")
                        }

                        MarkdownMessageView(document: MarkdownDocument(output))
                            .textSelection(.enabled)
                            .accessibilityIdentifier("scheduled-task.run-result.output")

                        if result?.hasUnsupportedContent == true {
                            Label("Some attachments or rich blocks from this run cannot be rendered here.", systemImage: "info.circle")
                                .bighelpFont(.metadata)
                                .foregroundStyle(theme.secondaryText)
                        }

                        outputActionRow(output)
                    }
                    .padding(.vertical, BighelpTokens.space4)
                } else if let fallbackPreviewText {
                    VStack(alignment: .leading, spacing: BighelpTokens.space12) {
                        MarkdownMessageView(document: MarkdownDocument(fallbackPreviewText))
                            .textSelection(.enabled)
                            .accessibilityIdentifier("scheduled-task.run-result.output")
                        outputActionRow(fallbackPreviewText)
                    }
                    .padding(.vertical, BighelpTokens.space4)
                } else {
                    HStack(spacing: BighelpTokens.space12) {
                        Image(systemName: effectiveStatus == .running ? "bolt.circle" : "doc.text")
                            .foregroundStyle(theme.tertiaryText)
                            .accessibilityHidden(true)
                        Text(effectiveStatus == .running
                             ? "This run is still in progress. Pull to refresh for its finished result."
                             : "This run finished without a written reply.")
                            .bighelpFont(.body)
                            .foregroundStyle(theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, minHeight: BighelpTokens.hitTarget, alignment: .leading)
                    .accessibilityIdentifier("scheduled-task.run-result.empty")
                }
            }
        } header: {
            ScheduledTaskSectionCaption(title: "Result", count: nil)
        }
        .listRowBackground(theme.surface)
    }

    @ViewBuilder
    private func unavailableContent(reason: String) -> some View {
        VStack(alignment: .leading, spacing: BighelpTokens.space12) {
            HStack(alignment: .top, spacing: BighelpTokens.space12) {
                Image(systemName: "clock.badge.exclamationmark")
                    .font(.bighelp(.title3))
                    .foregroundStyle(theme.secondaryText)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: BighelpTokens.space4) {
                    Text("Run result unavailable")
                        .bighelpFont(.label)
                        .foregroundStyle(theme.primaryText)
                    Text(reason)
                        .bighelpFont(.body)
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("scheduled-task.run-result.unavailable")
            if let verifiedNotificationPreview {
                Divider()
                VStack(alignment: .leading, spacing: BighelpTokens.space4) {
                    Text("Saved notification summary")
                        .bighelpFont(.metadata)
                        .foregroundStyle(theme.secondaryText)
                    MarkdownMessageView(document: MarkdownDocument(verifiedNotificationPreview))
                        .textSelection(.enabled)
                        .accessibilityIdentifier("scheduled-task.run-result.fallback-preview")
                }
                outputActionRow(verifiedNotificationPreview)
            }
        }
        .padding(.vertical, BighelpTokens.space4)
    }

    private func outputActionRow(_ text: String) -> some View {
        HStack(spacing: BighelpTokens.space12) {
            Button {
                UIPasteboard.general.string = text
                didCopyOutput = true
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    didCopyOutput = false
                }
            } label: {
                Label(didCopyOutput ? "Copied" : "Copy result", systemImage: didCopyOutput ? "checkmark" : "doc.on.doc")
                    .bighelpFont(.metadata)
            }
            .buttonStyle(.bordered)
            .tint(theme.secondaryText)
            .frame(minHeight: BighelpTokens.hitTarget)
            .accessibilityIdentifier("scheduled-task.run-result.copy")

            ShareLink(item: text) {
                Label("Share", systemImage: "square.and.arrow.up")
                    .bighelpFont(.metadata)
            }
            .buttonStyle(.bordered)
            .tint(theme.secondaryText)
            .frame(minHeight: BighelpTokens.hitTarget)
            .accessibilityIdentifier("scheduled-task.run-result.share")
        }
    }

    private func detailsSection(_ result: ScheduledTaskRunResult) -> some View {
        Section {
            DisclosureGroup(isExpanded: $isDetailsExpanded) {
                if let prompt = result.prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(alignment: .leading, spacing: BighelpTokens.space4) {
                        Text("Prompt")
                            .bighelpFont(.metadata)
                            .foregroundStyle(theme.secondaryText)
                        Text(prompt)
                            .bighelpFont(.body)
                            .foregroundStyle(theme.primaryText)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, BighelpTokens.space4)
                    .accessibilityIdentifier("scheduled-task.run-result.prompt")
                }

                if !result.intermediateAssistantMessages.isEmpty {
                    VStack(alignment: .leading, spacing: BighelpTokens.space8) {
                        Text("Earlier updates")
                            .bighelpFont(.metadata)
                            .foregroundStyle(theme.secondaryText)
                        ForEach(result.intermediateAssistantMessages) { message in
                            MarkdownMessageView(document: MarkdownDocument(message.text))
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.vertical, BighelpTokens.space4)
                }

                if !result.toolSteps.isEmpty {
                    VStack(alignment: .leading, spacing: BighelpTokens.space8) {
                        Text("Steps (\(result.toolSteps.count))")
                            .bighelpFont(.metadata)
                            .foregroundStyle(theme.secondaryText)
                        ForEach(result.toolSteps) { step in
                            VStack(alignment: .leading, spacing: BighelpTokens.space4) {
                                Label(step.name, systemImage: "wrench.and.screwdriver")
                                    .bighelpFont(.label)
                                    .foregroundStyle(theme.primaryText)
                                if nerdModeEnabled {
                                    if let arguments = step.arguments, !arguments.isEmpty {
                                        Text(arguments)
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(theme.secondaryText)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    if let stepResult = step.result, !stepResult.isEmpty {
                                        Text(stepResult)
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(theme.tertiaryText)
                                            .lineLimit(12)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .padding(.vertical, BighelpTokens.space4)
                    .accessibilityIdentifier("scheduled-task.run-result.steps")
                }
            } label: {
                Text("Prompt & steps")
                    .bighelpFont(.label)
                    .foregroundStyle(theme.primaryText)
                    .frame(minHeight: BighelpTokens.hitTarget)
            }
            .tint(theme.secondaryText)
            .accessibilityIdentifier("scheduled-task.run-result.details-toggle")
        }
        .listRowBackground(theme.surface)
    }

    private var technicalSection: some View {
        Section {
            if let runID = route.runID {
                metadataRow("Run session", runID)
            }
            if let taskID = resolvedTask?.id ?? route.taskID {
                metadataRow("Task ID", taskID)
            }
            metadataRow("Bot profile", route.agentID)
            if let model = result?.model ?? knownRun?.model ?? resolvedTask?.model {
                metadataRow("Model", model)
            }
        } header: {
            ScheduledTaskSectionCaption(title: "Technical details", count: nil)
        }
        .listRowBackground(theme.surface)
    }

    @ViewBuilder
    private var linksSection: some View {
        let task = route.showsTaskLink ? resolvedTask : nil
        let showAllTasks = route.showsTaskLink && task == nil && onOpenScheduledTasks != nil
        let originChatID = route.originChatSessionID
        if (task != nil && onOpenTask != nil) || showAllTasks || (originChatID != nil && onOpenOriginChat != nil) {
            Section {
                if let task, let onOpenTask {
                    Button { onOpenTask(task) } label: {
                        HStack(spacing: BighelpTokens.space12) {
                            Image(systemName: "calendar.badge.clock")
                                .foregroundStyle(theme.action)
                                .frame(width: 24)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("View task")
                                    .bighelpFont(.label)
                                    .foregroundStyle(theme.primaryText)
                                Text("Schedule, instructions, and other runs")
                                    .bighelpFont(.metadata)
                                    .foregroundStyle(theme.secondaryText)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.bighelp(.footnote).weight(.semibold))
                                .foregroundStyle(theme.tertiaryText)
                                .accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, minHeight: BighelpTokens.hitTarget, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("scheduled-task.run-result.view-task")
                } else if showAllTasks, let onOpenScheduledTasks {
                    Button { onOpenScheduledTasks() } label: {
                        HStack(spacing: BighelpTokens.space12) {
                            Image(systemName: "calendar.badge.clock")
                                .foregroundStyle(theme.action)
                                .frame(width: 24)
                                .accessibilityHidden(true)
                            Text("View scheduled tasks")
                                .bighelpFont(.label)
                                .foregroundStyle(theme.primaryText)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.bighelp(.footnote).weight(.semibold))
                                .foregroundStyle(theme.tertiaryText)
                                .accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, minHeight: BighelpTokens.hitTarget, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("scheduled-task.run-result.view-all-tasks")
                }

                if let originChatID, let onOpenOriginChat {
                    Button { onOpenOriginChat(originChatID) } label: {
                        HStack(spacing: BighelpTokens.space12) {
                            Image(systemName: "bubble.left.and.bubble.right")
                                .foregroundStyle(theme.secondaryText)
                                .frame(width: 24)
                                .accessibilityHidden(true)
                            Text("Open originating chat")
                                .bighelpFont(.label)
                                .foregroundStyle(theme.primaryText)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.bighelp(.footnote).weight(.semibold))
                                .foregroundStyle(theme.tertiaryText)
                                .accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, minHeight: BighelpTokens.hitTarget, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("scheduled-task.run-result.open-origin-chat")
                }
            }
            .listRowBackground(theme.surface)
        }
    }

    private func metadataRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .bighelpFont(.metadata)
                .foregroundStyle(theme.secondaryText)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(theme.primaryText)
                .textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }

    private func statusBadge(_ status: ScheduledTaskRunStatus) -> some View {
        let color: Color = switch status {
        case .completed: theme.success
        case .failed: theme.danger
        case .running: theme.action
        case .stopped, .unknown: theme.secondaryText
        }
        return Label(status.title, systemImage: status.systemImage)
            .bighelpFont(.metadata)
            .foregroundStyle(color)
            .padding(.horizontal, BighelpTokens.space8)
            .padding(.vertical, 3)
            .background(color.opacity(0.12), in: .capsule)
    }

    // MARK: - Loading

    private func load() async {
        if store.tasks.isEmpty {
            switch store.loadState {
            case .idle, .failed:
                await store.load()
            case .loading, .loaded:
                break
            }
        }
        guard let runID = route.runID, !route.agentID.isEmpty else { return }
        var runsLoadError: String?
        var searchedRunLimit: Int?
        var freshKnownRun: ScheduledTaskRun? = knownRun
        if runID.hasPrefix("cron_output:") {
            if let task = resolvedTask {
                let lookupLimit = 100
                // Always verify script-run availability against a fresh run-list read so a
                // revoked/denied host cannot be bypassed with stale cached rows.
                await store.loadRuns(id: task.id, agentID: task.agentID, limit: lookupLimit)
                if case .failed(let message) = store.runsLoadState(for: task) {
                    runsLoadError = message
                    freshKnownRun = nil
                } else {
                    freshKnownRun = knownRun
                    if freshKnownRun == nil, store.runs(for: task).count >= lookupLimit {
                        searchedRunLimit = lookupLimit
                    }
                }
            } else if case .failed(let message) = store.loadState {
                runsLoadError = message
                freshKnownRun = nil
            }
        }
        await store.loadRunResult(
            runID: runID,
            agentID: route.agentID,
            knownRun: freshKnownRun,
            runsLoadError: runsLoadError,
            searchedRunLimit: searchedRunLimit
        )
    }

    @BighelpThemeReader private var theme
}
