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
    /// keeps verified `delivery.` chat notifications opening their chat, distinguishes
    /// authoritatively expired/missing events from transient verification errors, and cancels
    /// superseded opens if another alert arrives or the selected host/owner changes.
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

        scheduledAlertOpenTask?.cancel()
        let openToken = UUID()
        scheduledAlertOpenToken = openToken
        let expectedHostID = hostID ?? hostRegistry?.selectedHostID
        let expectedHostGeneration = hostRegistry?.generation
        let expectedOwner = currentWorkspaceOwner

        @MainActor func isStillCurrent() -> Bool {
            !Task.isCancelled
                && scheduledAlertOpenToken == openToken
                && acceptsIncomingLinks
                && (expectedHostID == nil || hostRegistry?.selectedHostID == expectedHostID)
                && (expectedHostGeneration == nil || hostRegistry?.generation == expectedHostGeneration)
                && (expectedOwner == nil || currentWorkspaceOwner == expectedOwner)
        }

        scheduledAlertOpenTask = Task { @MainActor in
            defer {
                if scheduledAlertOpenToken == openToken {
                    scheduledAlertOpenTask = nil
                    scheduledAlertOpenToken = nil
                }
            }

            var verifiedDetail: BighelpManagedEventDetail?
            if let eventID, let managedNotifications {
                do {
                    let verified = try await managedNotifications.fetchVerifiedEvent(
                        eventID: eventID,
                        eventType: eventType,
                        isCurrent: isStillCurrent
                    )
                    guard isStillCurrent() else { return }
                    verifiedDetail = verified.detail
                } catch is CancellationError {
                    return
                } catch DirectHermesError.secureStorageChanged {
                    return
                } catch {
                    guard isStillCurrent() else { return }
                    if Self.isAuthoritativeUnavailableEvent(error) {
                        // Event expired or was pruned from the host notification journal: show
                        // the clean unavailable screen with no unverified preview or chat open.
                        let tasks = await scheduledTasksForAlert() ?? featureStore.scheduledTasks?.tasks ?? []
                        guard isStillCurrent() else { return }
                        let destination = BighelpScheduledAlertLinks.resolveScheduledRun(
                            eventDetail: nil,
                            eventType: eventType,
                            profileIDHint: profileID,
                            sessionReference: nil,
                            knownRunID: nil,
                            knownTaskID: nil,
                            fallbackPreviewHint: nil,
                            unavailableReasonHint: String(localized: "This notification's specific run is no longer available on your computer."),
                            records: [],
                            tasks: tasks
                        )
                        if case .runResult(let route) = destination {
                            openScheduledTaskRun(route)
                        }
                    } else {
                        // Transient network, auth, or validation failure: never open a chat from
                        // unverified push hints and never claim the run was deleted.
                        actionErrorMessage = String(localized: "This scheduled task alert couldn't be verified right now. Check your connection and try again.")
                    }
                    return
                }
            } else if eventID != nil, knownRunID == nil, !usesDemoFixtures {
                actionErrorMessage = String(localized: "This scheduled task alert couldn't be verified right now. Try again from Scheduled tasks.")
                return
            }

            guard isStillCurrent() else { return }
            let tasks = await scheduledTasksForAlert() ?? featureStore.scheduledTasks?.tasks ?? []
            guard isStillCurrent() else { return }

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
                    guard isStillCurrent() else { return }
                    openSession(record.summary)
                    return
                }
                do {
                    let record = try await sessionCatalog.resolveStoredSession(
                        profileID: resolvedProfile,
                        storedSessionID: storedSessionID
                    )
                    guard isStillCurrent() else { return }
                    openSession(record.summary)
                } catch is CancellationError {
                    return
                } catch {
                    guard isStillCurrent() else { return }
                    actionErrorMessage = String(localized: "This conversation could not be opened. Try again from Chats.")
                }

            case .runResult(let route):
                guard isStillCurrent() else { return }
                openScheduledTaskRun(route)
            }
        }
    }

    private static func isAuthoritativeUnavailableEvent(_ error: any Error) -> Bool {
        guard let hostError = error as? DirectHostNotificationError else { return false }
        if case .rejected(let status, let code) = hostError {
            return status == 404 || status == 410
                || ["not_found", "event_not_found", "event_expired"].contains(code.lowercased())
        }
        return false
    }
}
