import Foundation

/// Where a tapped scheduled task alert goes.
///
/// A scheduled run happens in a session of its own that no chat list shows. A host that knows
/// where the job was made (the bighelp plugin's `scheduled_links.py`) names that chat as
/// `scheduled.chat.<session>`, or the job itself as `scheduled.job.<job>`, hashed with the agent
/// like any chat. It does so only for phones that asked (`scheduledLinks` in this phone's
/// preferences on the host). These names never equal a chat's own reference, so a scheduled alert
/// is never taken for a reply in the chat it names: that chat doesn't show the run's text.
enum BighelpScheduledAlertLinks {
    static let chatPrefix = "scheduled.chat."
    static let jobPrefix = "scheduled.job."
    static let deliveryTurnPrefix = "delivery."

    enum Place: Equatable {
        /// The chat the job was made in, or (from an older plugin) the run's own session.
        case chat(SessionRecord)
        /// The job, in Scheduled tasks.
        case task(ScheduledTask)
        /// The agent's Scheduled tasks: the job is gone, or the alert named a run the phone can't find.
        case tasks(agentID: String)
    }

    enum ScheduledRunDestination: Equatable {
        /// A `delivery.` notification (`bighelp_send_notification`) that belongs to a regular chat.
        case deliveryChat(profileID: String, storedSessionID: String)
        /// Open a specific scheduled run's full result view (or its clear unavailable state).
        case runResult(ScheduledTaskRunRoute)
    }

    static func isScheduledRun(_ eventType: String?) -> Bool {
        eventType == "scheduled.completed" || eventType == "scheduled.failed"
    }

    /// Distinguishes an explicit chat delivery notification (`bighelp_send_notification`,
    /// `delivery=True`, whose `turnId` starts with `delivery.`) from an automated scheduled run.
    static func isDeliveryNotification(turnID: String) -> Bool {
        turnID.hasPrefix(deliveryTurnPrefix)
    }

    /// Finds the agent's task whose ID is encoded in a Hermes cron run session ID
    /// (`cron_<jobID>_<timestamp>` or `cron_output:<jobID>:<timestamp>`).
    static func task(forCronRunID runID: String, profileID: String, in tasks: [ScheduledTask]) -> ScheduledTask? {
        let profileTasks = tasks.filter { $0.agentID.utf8.elementsEqual(profileID.utf8) }
        guard !profileTasks.isEmpty else { return nil }

        let matches: [ScheduledTask]
        if runID.hasPrefix("cron_output:") {
            matches = profileTasks.filter { runID.hasPrefix("cron_output:\($0.id):") }
        } else if runID.hasPrefix("cron_") {
            matches = profileTasks.filter { runID.hasPrefix("cron_\($0.id)_") }
        } else {
            return nil
        }

        guard let longest = matches.map(\.id.count).max() else { return nil }
        let best = matches.filter { $0.id.count == longest }
        return best.count == 1 ? best[0] : nil
    }

    /// Resolves where a tapped scheduled-task notification should navigate.
    static func resolveScheduledRun(
        eventDetail: BighelpManagedEventDetail?,
        eventType: String,
        profileIDHint: String?,
        sessionReference: String?,
        knownRunID: String? = nil,
        knownTaskID: String? = nil,
        fallbackPreviewHint: String? = nil,
        unavailableReasonHint: String? = nil,
        records: [SessionRecord],
        tasks: [ScheduledTask]
    ) -> ScheduledRunDestination {
        let statusHint: ScheduledTaskRunStatus = eventType == "scheduled.failed" ? .failed : .completed

        if let detail = eventDetail {
            if isDeliveryNotification(turnID: detail.turnId) {
                return .deliveryChat(profileID: detail.profile, storedSessionID: detail.sessionId)
            }
            let matchedTask = task(forCronRunID: detail.sessionId, profileID: detail.profile, in: tasks)
                ?? sessionReference.flatMap { task(reference: $0, profileID: detail.profile, in: tasks) }
            let originChat = sessionReference.flatMap { chat(reference: $0, profileID: detail.profile, in: records) }
            return .runResult(ScheduledTaskRunRoute(
                runID: detail.sessionId,
                agentID: detail.profile,
                taskID: matchedTask?.id,
                taskNameHint: matchedTask?.displayName,
                agentNameHint: detail.agent.name,
                occurredAtHint: Date(timeIntervalSince1970: TimeInterval(detail.occurredAt)),
                statusHint: statusHint,
                fallbackPreview: detail.content.text,
                originChatSessionID: originChat?.id,
                unavailableReason: nil,
                showsTaskLink: true
            ))
        }

        let resolvedProfile = profileIDHint ?? ""
        // If no verified event detail was returned (for example, an older notification whose event
        // aged out of the host), check whether the reference directly names a saved chat (such as
        // a `delivery.` chat alert) before falling back to the scheduled-run unavailable view.
        if knownRunID == nil,
           let sessionReference,
           !resolvedProfile.isEmpty,
           let directChat = SessionRecord.matching(reference: sessionReference, profileID: resolvedProfile, in: records),
           let storedID = directChat.remoteStoredID {
            return .deliveryChat(profileID: resolvedProfile, storedSessionID: storedID)
        }

        let matchedTask: ScheduledTask? = {
            if let knownTaskID, !resolvedProfile.isEmpty {
                let exact = tasks.filter {
                    $0.agentID.utf8.elementsEqual(resolvedProfile.utf8) && $0.id.utf8.elementsEqual(knownTaskID.utf8)
                }
                if exact.count == 1 { return exact[0] }
            }
            if let knownRunID, !resolvedProfile.isEmpty,
               let byRun = task(forCronRunID: knownRunID, profileID: resolvedProfile, in: tasks) {
                return byRun
            }
            if let sessionReference, !resolvedProfile.isEmpty {
                return task(reference: sessionReference, profileID: resolvedProfile, in: tasks)
            }
            return nil
        }()
        let originChat = sessionReference.flatMap {
            resolvedProfile.isEmpty ? nil : chat(reference: $0, profileID: resolvedProfile, in: records)
        }

        let reason: String? = knownRunID == nil
            ? (unavailableReasonHint ?? "This notification's specific run is no longer available on your computer.")
            : unavailableReasonHint

        return .runResult(ScheduledTaskRunRoute(
            runID: knownRunID,
            agentID: resolvedProfile,
            taskID: matchedTask?.id ?? knownTaskID,
            taskNameHint: matchedTask?.displayName,
            statusHint: statusHint,
            fallbackPreview: fallbackPreviewHint,
            originChatSessionID: originChat?.id,
            unavailableReason: reason,
            showsTaskLink: true
        ))
    }

    /// The saved one-agent chat a scheduled alert names.
    static func chat(reference: String, profileID: String, in records: [SessionRecord]) -> SessionRecord? {
        let matches = records.filter { record in
            record.kind == .direct && record.agentIDs == [profileID]
                && record.remoteStoredID.map {
                    ManagedNotificationValidation.sessionReference(profile: profileID, session: chatPrefix + $0) == reference
                } == true
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// The agent's job a scheduled alert names.
    static func task(reference: String, profileID: String, in tasks: [ScheduledTask]) -> ScheduledTask? {
        let matches = tasks.filter { task in
            task.agentID.utf8.elementsEqual(profileID.utf8)
                && ManagedNotificationValidation.sessionReference(profile: profileID, session: jobPrefix + task.id) == reference
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// Where an alert's reference leads, from what the phone has. Any alert opens a chat it names.
    /// A scheduled run's alert also opens its job and, once the agent's tasks are known (`tasks`
    /// isn't nil) and nothing matched, that agent's Scheduled tasks. Nil: nothing yet.
    static func place(reference: String, profileID: String, records: [SessionRecord],
                      tasks: [ScheduledTask]?, isScheduledRun: Bool) -> Place? {
        if let record = SessionRecord.matching(reference: reference, profileID: profileID, in: records) {
            return .chat(record)
        }
        guard isScheduledRun else { return nil }
        if let record = chat(reference: reference, profileID: profileID, in: records) { return .chat(record) }
        guard let tasks else { return nil }
        if let task = task(reference: reference, profileID: profileID, in: tasks) { return .task(task) }
        return .tasks(agentID: profileID)
    }
}
