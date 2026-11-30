import SwiftUI

// MARK: - Scheduled task alerts

extension RootShellView {
    /// The scheduled tasks a tapped alert may name, read from the computer; nil when they can't load now.
    func scheduledTasksForAlert() async -> [ScheduledTask]? {
        guard let store = featureStore.scheduledTasks else { return nil }
        await store.load()
        return store.loadState == .loaded ? store.tasks : nil
    }

    /// A tapped scheduled task alert's job, where Scheduled tasks shows it with its runs.
    func openScheduledAlertTask(_ task: ScheduledTask) {
        // The bot's routines open over where the person is, and the task over them.
        performFleetOpen(.task(jobID: task.id, profileID: task.agentID))
    }

    /// A tapped scheduled task alert whose job is gone, or whose job the phone can't find: the
    /// agent's Scheduled tasks, never another chat.
    func openScheduledAlertTasks(agentID: String) {
        performFleetOpen(.routines(profileID: agentID))
    }

    /// Pushes a specific scheduled task run's full result screen (read-only; never triggers a run).
    func openScheduledTaskRun(_ route: ScheduledTaskRunRoute) {
        let destination = AppRoute.scheduledTaskRun(route)
        guard appState.path.last != destination else { return }
        openPrepared(destination)
    }

    /// Resolves a tapped scheduled task notification to its specific run's full result.
    /// Verifies the managed event detail with the host to obtain the exact run session ID,
    /// keeps `delivery.` chat notifications opening their chat, and shows a clear unavailable
    /// fallback with navigation to the task when the specific run can no longer be retrieved.
    func openNotifiedScheduledRun(
        _ open: BighelpExternalSessionOpen,
        hostID: UUID?,
        profileID: String?,
        eventID: String?,
        eventType: String,
        sessionReference: String?,
        knownRunID: String?,
        knownTaskID: String?,
        fallbackPreview: String?,
        unavailableReason: String?
    ) {
        if open.switchedHost != nil, let hostID, hostRegistry?.selectedHostID != hostID {
            _ = BighelpExternalSessionOpenCenter.shared.consume(open)
            return
        }
        if holdsOpenForSwitchedComputer(open) { return }
        guard nativeRuntime != nil || usesDemoFixtures else { return }
        if let hostID, hostRegistry?.selectedHostID != hostID {
            _ = BighelpExternalSessionOpenCenter.shared.consume(open)
            return
        }
        guard acceptsIncomingLinks, BighelpExternalSessionOpenCenter.shared.consume(open) else { return }

        let expectedHostID = hostID ?? hostRegistry?.selectedHostID
        Task { @MainActor in
            var verifiedDetail: BighelpManagedEventDetail?
            if let eventID, let managedNotifications {
                do {
                    let verified = try await managedNotifications.fetchVerifiedEvent(
                        eventID: eventID,
                        eventType: eventType
                    ) {
                        !Task.isCancelled && (expectedHostID == nil || hostRegistry?.selectedHostID == expectedHostID)
                    }
                    verifiedDetail = verified.detail
                } catch is CancellationError {
                    return
                } catch {
                    verifiedDetail = nil
                }
            }
            guard !Task.isCancelled,
                  expectedHostID == nil || hostRegistry?.selectedHostID == expectedHostID else {
                return
            }

            let tasks = await scheduledTasksForAlert() ?? featureStore.scheduledTasks?.tasks ?? []
            guard !Task.isCancelled,
                  expectedHostID == nil || hostRegistry?.selectedHostID == expectedHostID else {
                return
            }

            let destination = BighelpScheduledAlertLinks.resolveScheduledRun(
                eventDetail: verifiedDetail,
                eventType: eventType,
                profileIDHint: profileID,
                sessionReference: sessionReference,
                knownRunID: knownRunID,
                knownTaskID: knownTaskID,
                fallbackPreviewHint: fallbackPreview,
                unavailableReasonHint: unavailableReason,
                records: sessionCatalog.records,
                tasks: tasks
            )

            switch destination {
            case .deliveryChat(let resolvedProfile, let storedSessionID):
                if let record = SessionRecord.matching(
                    storedID: storedSessionID,
                    profileID: resolvedProfile,
                    in: sessionCatalog.records
                ) {
                    openSession(record.summary)
                    return
                }
                do {
                    let record = try await sessionCatalog.resolveStoredSession(
                        profileID: resolvedProfile,
                        storedSessionID: storedSessionID
                    )
                    openSession(record.summary)
                } catch is CancellationError {
                    return
                } catch {
                    actionErrorMessage = String(localized: "This conversation could not be opened. Try again from Chats.")
                }

            case .runResult(let route):
                openScheduledTaskRun(route)
            }
        }
    }
}
