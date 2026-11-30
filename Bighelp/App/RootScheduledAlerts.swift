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

    /// Cancels any in-flight scheduled-task notification verification or navigation so a competing
    /// navigation, host/account change, or foreground exit cannot be overwritten by a stale result.
    /// When `preservingSwitchedHost` matches a pending cross-host scheduled open's target host,
    /// the intended switch itself is preserved while any earlier task is still cancelled.
    func cancelPendingScheduledAlertOpen(preservingSwitchedHost hostID: UUID? = nil) {
        BighelpExternalSessionOpenCenter.shared.cancelPendingScheduledOpen(preservingSwitchedHost: hostID)
        scheduledAlertOpenTask?.cancel()
        scheduledAlertOpenTask = nil
        scheduledAlertOpenToken = nil
    }

    /// Resolves a tapped scheduled task notification to its specific run's full result.
    /// Uses an already-verified event detail from `BighelpManagedNotificationComposition` or
    /// verifies the managed event with the host to obtain the exact run session ID, keeps
    /// verified `delivery.` chat notifications opening their chat, distinguishes authoritatively
    /// expired/missing events from transient verification errors, and cancels superseded opens
    /// if another alert, competing navigation, host/owner change, grant revocation/expiry, or
    /// foreground exit occurs.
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
        unavailableReason: String?,
        verifiedDetail preverifiedDetail: BighelpManagedEventDetail? = nil,
        ownerGeneration: UUID? = nil,
        epoch: UUID? = nil
    ) {
        if let ownerGeneration, hostRegistry?.generation != ownerGeneration {
            _ = BighelpExternalSessionOpenCenter.shared.consume(open)
            return
        }
        if let epoch, BighelpExternalSessionOpenCenter.shared.scheduledOpenEpoch != epoch {
            _ = BighelpExternalSessionOpenCenter.shared.consume(open)
            return
        }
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
        if let preverifiedDetail,
           let managedNotifications,
           let activeHostID = hostID ?? hostRegistry?.selectedHostID,
           !managedNotifications.isVerifiedEventStillAuthorized(
               eventID: preverifiedDetail.eventId,
               eventType: preverifiedDetail.eventType,
               hostID: activeHostID,
               profile: preverifiedDetail.profile
           ) {
            _ = BighelpExternalSessionOpenCenter.shared.consume(open)
            return
        }
        guard acceptsIncomingLinks, BighelpExternalSessionOpenCenter.shared.consume(open) else { return }

        scheduledAlertOpenTask?.cancel()
        scheduledAlertOpenTask = nil
        let openToken = UUID()
        scheduledAlertOpenToken = openToken
        let expectedHostID = hostID ?? hostRegistry?.selectedHostID
        let expectedHostGeneration = ownerGeneration ?? hostRegistry?.generation
        let expectedOwner = currentWorkspaceOwner

        @MainActor func isStillCurrent(checking detail: BighelpManagedEventDetail? = nil) -> Bool {
            guard !Task.isCancelled
                && scheduledAlertOpenToken == openToken
                && (epoch == nil || BighelpExternalSessionOpenCenter.shared.scheduledOpenEpoch == epoch)
                && acceptsIncomingLinks
                && (scenePhase == .active || usesDemoFixtures)
                && (expectedHostID == nil || hostRegistry?.selectedHostID == expectedHostID)
                && (expectedHostGeneration == nil || hostRegistry?.generation == expectedHostGeneration)
                && (expectedOwner == nil || currentWorkspaceOwner == expectedOwner) else {
                return false
            }
            if let detail = detail ?? preverifiedDetail,
               let managedNotifications,
               let expectedHostID {
                return managedNotifications.isVerifiedEventStillAuthorized(
                    eventID: detail.eventId,
                    eventType: detail.eventType,
                    hostID: expectedHostID,
                    profile: detail.profile
                )
            }
            return true
        }

        scheduledAlertOpenTask = Task { @MainActor in
            defer {
                if scheduledAlertOpenToken == openToken {
                    scheduledAlertOpenTask = nil
                    scheduledAlertOpenToken = nil
                }
            }

            var verifiedDetail: BighelpManagedEventDetail? = preverifiedDetail
            if verifiedDetail == nil, let eventID, let managedNotifications {
                do {
                    let verified = try await managedNotifications.fetchVerifiedEvent(
                        eventID: eventID,
                        eventType: eventType,
                        isCurrent: { isStillCurrent() }
                    )
                    guard isStillCurrent(checking: verified.detail) else { return }
                    verifiedDetail = verified.detail
                } catch is CancellationError {
                    return
                } catch DirectHermesError.secureStorageChanged {
                    return
                } catch {
                    guard isStillCurrent() else { return }
                    if BighelpScheduledAlertLinks.isAuthoritativeMissingEvent(error) {
                        // Event expired or was pruned from the host notification journal: show
                        // a neutral unavailable screen with no unverified profile, outcome, or preview.
                        let destination = BighelpScheduledAlertLinks.resolveScheduledRun(
                            eventDetail: nil,
                            eventType: "scheduled.unknown",
                            profileIDHint: nil,
                            sessionReference: nil,
                            knownRunID: nil,
                            knownTaskID: nil,
                            fallbackPreviewHint: nil,
                            unavailableReasonHint: String(localized: "This notification's details could not be loaded from your computer."),
                            records: [],
                            tasks: []
                        )
                        if case .runResult(let route) = destination {
                            openScheduledTaskRun(route)
                        }
                    } else {
                        // Transient network, auth, inactive enrollment, or validation failure:
                        // never open a chat from unverified push hints and never claim the run was deleted.
                        actionErrorMessage = String(localized: "This scheduled task alert couldn't be verified right now. Check your connection and try again.")
                    }
                    return
                }
            } else if verifiedDetail == nil, eventID != nil, knownRunID == nil, !usesDemoFixtures {
                actionErrorMessage = String(localized: "This scheduled task alert couldn't be verified right now. Try again from Scheduled tasks.")
                return
            }

            guard isStillCurrent(checking: verifiedDetail) else { return }
            let tasks = await scheduledTasksForAlert() ?? featureStore.scheduledTasks?.tasks ?? []
            guard isStillCurrent(checking: verifiedDetail) else { return }

            let destination = BighelpScheduledAlertLinks.resolveScheduledRun(
                eventDetail: verifiedDetail,
                eventType: eventType,
                profileIDHint: profileID,
                sessionReference: verifiedDetail == nil ? sessionReference : nil,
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
                    guard isStillCurrent(checking: verifiedDetail) else { return }
                    openSession(record.summary)
                    return
                }
                do {
                    let record = try await sessionCatalog.resolveStoredSession(
                        profileID: resolvedProfile,
                        storedSessionID: storedSessionID
                    )
                    guard isStillCurrent(checking: verifiedDetail) else { return }
                    openSession(record.summary)
                } catch is CancellationError {
                    return
                } catch {
                    guard isStillCurrent(checking: verifiedDetail) else { return }
                    actionErrorMessage = String(localized: "This conversation could not be opened. Try again from Chats.")
                }

            case .runResult(let route):
                guard isStillCurrent(checking: verifiedDetail) else { return }
                openScheduledTaskRun(route)
            }
        }
    }
}
