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
    /// Validates the trailing run-suffix format and returns nil when ambiguous so overlapping or
    /// deleted task ID prefixes never steal another task's run.
    static func task(forCronRunID runID: String, profileID: String, in tasks: [ScheduledTask]) -> ScheduledTask? {
        let profileTasks = tasks.filter { $0.agentID.utf8.elementsEqual(profileID.utf8) }
        guard !profileTasks.isEmpty else { return nil }

        let matches: [ScheduledTask]
        if runID.hasPrefix("cron_output:") {
            let parts = runID.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == "cron_output", !parts[1].isEmpty, !parts[2].isEmpty else {
                return nil
            }
            let jobID = String(parts[1])
            matches = profileTasks.filter { $0.id.utf8.elementsEqual(jobID.utf8) }
        } else if runID.hasPrefix("cron_") {
            matches = profileTasks.filter { task in
                let prefix = "cron_\(task.id)_"
                guard runID.hasPrefix(prefix), runID.count > prefix.count else { return false }
                let suffix = runID.dropFirst(prefix.count)
                return isValidCronRunSuffix(suffix)
            }
        } else {
            return nil
        }

        return matches.count == 1 ? matches[0] : nil
    }

    /// Accepts exact Hermes cron timestamp suffixes (`20260417_070000`, `20260417_070000_123456`,
    /// or 10–13 digit epoch timestamps like `1744876800`), rejecting arbitrary words or short numbers
    /// (e.g. `daily_1744876800` or `2026_1744876800`) so a shorter task ID cannot steal a deleted
    /// longer task's run.
    private static func isValidCronRunSuffix(_ suffix: Substring) -> Bool {
        let parts = suffix.split(separator: "_", omittingEmptySubsequences: false)
        if parts.count == 1 {
            // Unix epoch seconds (10 digits) or milliseconds (13 digits).
            return (10...13).contains(parts[0].count) && parts[0].allSatisfy { $0.isASCII && $0.isNumber }
        }
        if parts.count == 2 || parts.count == 3 {
            // Hermes datetime format: YYYYMMDD_HHMMSS (with optional trailing microseconds/counter).
            let dateOK = parts[0].count == 8 && parts[0].allSatisfy { $0.isASCII && $0.isNumber }
            let timeOK = parts[1].count == 6 && parts[1].allSatisfy { $0.isASCII && $0.isNumber }
            guard dateOK, timeOK else { return false }
            if parts.count == 3 {
                return !parts[2].isEmpty && parts[2].count <= 12 && parts[2].allSatisfy { $0.isASCII && $0.isNumber }
            }
            return true
        }
        return false
    }

    /// True only when the host notification plugin explicitly reported that the specific event
    /// or its run session expired or is no longer present — NOT for inactive/missing enrollment,
    /// auth, or transport errors.
    static func isAuthoritativeMissingEvent(_ error: any Error) -> Bool {
        guard let hostError = error as? DirectHostNotificationError else { return false }
        if case .rejected(let status, let code) = hostError {
            let normalized = code.lowercased()
            if [
                "notification_event_unknown",
                "notification_event_expired",
                "notification_session_unknown",
                "notification_session_unavailable",
                "event_not_found",
                "event_expired",
            ].contains(normalized) {
                return true
            }
            return status == 410
                && normalized != "notification_grant_inactive"
                && normalized != "notification_credentials_revoked"
        }
        return false
    }

    /// Resolves where a tapped scheduled-task notification should navigate.
    /// Opening a saved `delivery.` chat requires an authoritative `eventDetail` verified with
    /// the host; unverified push hints never resolve to a local chat.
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
        let statusHint: ScheduledTaskRunStatus = switch eventType {
        case "scheduled.failed": .failed
        case "scheduled.completed": .completed
        default: .unknown
        }

        if let detail = eventDetail {
            if isDeliveryNotification(turnID: detail.turnId) {
                return .deliveryChat(profileID: detail.profile, storedSessionID: detail.sessionId)
            }
            // Derive task linkage strictly from the verified event detail (`detail.sessionId` and
            // `detail.profile`); ignore any unauthenticated push-envelope `sessionReference`.
            let matchedTask = task(forCronRunID: detail.sessionId, profileID: detail.profile, in: tasks)
            return .runResult(ScheduledTaskRunRoute(
                runID: detail.sessionId,
                agentID: detail.profile,
                taskID: matchedTask?.id,
                taskNameHint: matchedTask?.displayName,
                agentNameHint: detail.agent.name,
                occurredAtHint: Date(timeIntervalSince1970: TimeInterval(detail.occurredAt)),
                statusHint: statusHint,
                fallbackPreview: detail.content.text,
                originChatSessionID: nil,
                unavailableReason: nil,
                showsTaskLink: true
            ))
        }

        let resolvedProfile = profileIDHint ?? ""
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
        let originChat = knownRunID != nil ? sessionReference.flatMap {
            resolvedProfile.isEmpty ? nil : chat(reference: $0, profileID: resolvedProfile, in: records)
        } : nil

        let reason: String? = knownRunID == nil
            ? (unavailableReasonHint ?? "This notification's specific run is no longer available on your computer.")
            : unavailableReasonHint

        return .runResult(ScheduledTaskRunRoute(
            runID: knownRunID,
            agentID: resolvedProfile,
            taskID: matchedTask?.id ?? knownTaskID,
            taskNameHint: matchedTask?.displayName,
            statusHint: statusHint,
            fallbackPreview: knownRunID != nil ? fallbackPreviewHint : nil,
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
