import Foundation
import Testing
@testable import Bighelp

/// A scheduled task's alert used to name the run's own session, which no chat list shows. Hosts
/// that know where the job was made (bighelp plugin `scheduled_links.py`) name that chat
/// (`scheduled.chat.<session>`) or the job itself (`scheduled.job.<job>`) instead; a tap opens it.
@MainActor
struct ScheduledAlertLinkTests {
    private func reference(_ profile: String, _ coordinate: String) -> String {
        ManagedNotificationValidation.sessionReference(profile: profile, session: coordinate)
    }

    private let chat = SessionRecord(id: "native-session-v1:trip", kind: .direct, agentIDs: ["juniper"], title: "Trip",
                                     remoteStoredID: "20261020_090000_ab12cd")
    private let other = SessionRecord(id: "native-session-v1:garden", kind: .direct, agentIDs: ["juniper"], title: "Garden",
                                      remoteStoredID: "20261019_080000_ffffff")
    private let otherAgent = SessionRecord(id: "native-session-v1:atlas", kind: .direct, agentIDs: ["atlas"], title: "Same id",
                                           remoteStoredID: "20261020_090000_ab12cd")
    private let run = SessionRecord(id: "native-session-v1:run", kind: .direct, agentIDs: ["juniper"], title: "Morning weather",
                                    remoteStoredID: "cron_a1b2c3d4e5f6_20261021_070000", remoteSource: "cron")
    private let tasks: [ScheduledTask] = [
        .fixture(id: "a1b2c3d4e5f6", agentID: "juniper", name: "Morning weather"),
        .fixture(id: "a1b2c3d4e5f6", agentID: "atlas", name: "Same id, another agent"),
        .fixture(id: "0f0f0f0f0f0f", agentID: "juniper", name: "Weekly review"),
    ]

    @Test func theAlertOpensTheChatTheJobWasMadeIn() {
        let records = [other, otherAgent, chat, run]
        let link = reference("juniper", "scheduled.chat.20261020_090000_ab12cd")
        #expect(BighelpScheduledAlertLinks.place(reference: link, profileID: "juniper", records: records,
                                                 tasks: tasks, isScheduledRun: true) == .chat(chat))
        // Another agent's chat with the same stored ID is never opened for it.
        #expect(BighelpScheduledAlertLinks.place(reference: link, profileID: "atlas", records: records,
                                                 tasks: tasks, isScheduledRun: true) == .tasks(agentID: "atlas"))
    }

    @Test func aScheduledLinkIsNeverTakenForAReplyInThatChat() {
        let link = reference("juniper", "scheduled.chat.20261020_090000_ab12cd")
        // The chat-on-screen check, the clearing on open and the newer-reply rule all read the plain reference.
        #expect(SessionRecord.matching(reference: link, profileID: "juniper", in: [chat]) == nil)
        #expect(link != reference("juniper", "20261020_090000_ab12cd"))
    }

    @Test func withoutTheChatTheAlertOpensTheJob() {
        let link = reference("juniper", "scheduled.job.a1b2c3d4e5f6")
        #expect(BighelpScheduledAlertLinks.place(reference: link, profileID: "juniper", records: [chat],
                                                 tasks: tasks, isScheduledRun: true) == .task(tasks[0]))
        #expect(BighelpScheduledAlertLinks.place(reference: link, profileID: "atlas", records: [],
                                                 tasks: tasks, isScheduledRun: true) == .tasks(agentID: "atlas"))
    }

    @Test func aJobThatIsGoneOpensTheAgentsScheduledTasks() {
        let link = reference("juniper", "scheduled.job.deadbeef0000")
        #expect(BighelpScheduledAlertLinks.place(reference: link, profileID: "juniper", records: [chat],
                                                 tasks: tasks, isScheduledRun: true) == .tasks(agentID: "juniper"))
        // Tasks that couldn't load yet: no answer, so the caller can load them and ask again.
        #expect(BighelpScheduledAlertLinks.place(reference: link, profileID: "juniper", records: [chat],
                                                 tasks: nil, isScheduledRun: true) == nil)
    }

    /// An older plugin names the run itself; the run's own session still opens as before.
    @Test func anOlderPluginsRunReferenceOpensTheRunAsBefore() {
        let link = reference("juniper", "cron_a1b2c3d4e5f6_20261021_070000")
        #expect(BighelpScheduledAlertLinks.place(reference: link, profileID: "juniper", records: [chat, run],
                                                 tasks: tasks, isScheduledRun: true) == .chat(run))
    }

    @Test func otherAlertsKeepTheirOwnRules() {
        let link = reference("juniper", "scheduled.job.a1b2c3d4e5f6")
        #expect(BighelpScheduledAlertLinks.place(reference: link, profileID: "juniper", records: [chat],
                                                 tasks: tasks, isScheduledRun: false) == nil)
        #expect(BighelpScheduledAlertLinks.place(reference: reference("juniper", "20261020_090000_ab12cd"),
                                                 profileID: "juniper", records: [chat], tasks: nil,
                                                 isScheduledRun: false) == .chat(chat))
        #expect(BighelpScheduledAlertLinks.isScheduledRun("scheduled.completed"))
        #expect(BighelpScheduledAlertLinks.isScheduledRun("scheduled.failed"))
        #expect(!BighelpScheduledAlertLinks.isScheduledRun("session.completed"))
        #expect(!BighelpScheduledAlertLinks.isScheduledRun(nil))
    }

    /// Two jobs made in one chat share its link, so one task's alert never removes another's.
    @Test func scheduledAlertsStayInNotificationCenter() {
        let link = reference("juniper", "scheduled.chat.20261020_090000_ab12cd")
        let delivered = [BighelpNotificationGrouping.Delivered(identifier: "earlier", chat: link, eventType: "scheduled.completed")]
        #expect(BighelpNotificationGrouping.superseded(by: "scheduled.completed", chat: link, among: delivered,
                                                       except: "newer").isEmpty)
        #expect(BighelpNotificationGrouping.superseded(by: "session.completed", chat: link, among: delivered,
                                                       except: "newer").isEmpty)
    }

    @Test func hostsSayWhetherTheyNameTheJobsChat() throws {
        func capabilities(_ preferences: String) throws -> BighelpManagedCapabilities {
            try JSONDecoder().decode(BighelpManagedCapabilities.self, from: Data("""
            {"version":1,"hostKeyId":"k","hostPublicKey":"p","managedEnrollmentSupported":true,
             "producerCapabilities":{"sessionCompletion":true,"sessionFailure":true,"richLiveActivity":true,
             "nativeApproval":true,"nativeClarification":true},\(preferences)}
            """.utf8))
        }
        #expect(try capabilities(#""preferences":{"peerChats":true,"workflows":true,"scheduledLinks":true}"#)
            .supportsScheduledAlertLinks)
        #expect(try !capabilities(#""preferences":{"peerChats":true,"workflows":true}"#).supportsScheduledAlertLinks)
        #expect(try !capabilities(#""preferences":null"#).supportsScheduledAlertLinks)
    }

    @Test func resolvesVerifiedScheduledAlertToSpecificRunResult() {
        let olderDetail = BighelpManagedEventDetail(
            eventId: "grant-1:aaa",
            eventType: "scheduled.completed",
            profile: "juniper",
            sessionId: "cron_a1b2c3d4e5f6_20261020_070000",
            turnId: "cron-turn-1",
            occurredAt: 1_760_943_600,
            agent: .init(id: "juniper", name: "Juniper", avatarSha256: String(repeating: "a", count: 64)),
            content: .init(kind: "scheduled", text: "Oct 20 weather summary")
        )
        let newerDetail = BighelpManagedEventDetail(
            eventId: "grant-1:bbb",
            eventType: "scheduled.completed",
            profile: "juniper",
            sessionId: "cron_a1b2c3d4e5f6_20261021_070000",
            turnId: "cron-turn-2",
            occurredAt: 1_761_030_000,
            agent: .init(id: "juniper", name: "Juniper", avatarSha256: String(repeating: "a", count: 64)),
            content: .init(kind: "scheduled", text: "Oct 21 weather summary")
        )
        let chatLink = reference("juniper", "scheduled.chat.20261020_090000_ab12cd")

        let olderDest = BighelpScheduledAlertLinks.resolveScheduledRun(
            eventDetail: olderDetail,
            eventType: "scheduled.completed",
            profileIDHint: "juniper",
            sessionReference: chatLink,
            records: [chat, other],
            tasks: tasks
        )
        let newerDest = BighelpScheduledAlertLinks.resolveScheduledRun(
            eventDetail: newerDetail,
            eventType: "scheduled.completed",
            profileIDHint: "juniper",
            sessionReference: chatLink,
            records: [chat, other],
            tasks: tasks
        )

        guard case .runResult(let olderRoute) = olderDest,
              case .runResult(let newerRoute) = newerDest else {
            Issue.record("Expected both scheduled alerts to resolve to runResult")
            return
        }
        #expect(olderRoute.runID == "cron_a1b2c3d4e5f6_20261020_070000")
        #expect(newerRoute.runID == "cron_a1b2c3d4e5f6_20261021_070000")
        #expect(olderRoute.taskID == "a1b2c3d4e5f6")
        // Unauthenticated push-envelope `sessionReference` is ignored after host verification.
        #expect(olderRoute.originChatSessionID == nil)
        #expect(olderRoute.fallbackPreview == "Oct 20 weather summary")
        #expect(olderRoute.showsTaskLink)
    }

    @Test func verifiedEventIgnoresSpoofedPushSessionReference() {
        let verifiedDetail = BighelpManagedEventDetail(
            eventId: "grant-1:spoof",
            eventType: "scheduled.completed",
            profile: "juniper",
            sessionId: "local-opaque-run-id",
            turnId: "cron-turn-9",
            occurredAt: 1_761_030_000,
            agent: .init(id: "juniper", name: "Juniper", avatarSha256: String(repeating: "a", count: 64)),
            content: .init(kind: "scheduled", text: "Verified run output")
        )
        let spoofedJobLink = reference("juniper", "scheduled.job.0f0f0f0f0f0f")
        let destination = BighelpScheduledAlertLinks.resolveScheduledRun(
            eventDetail: verifiedDetail,
            eventType: "scheduled.completed",
            profileIDHint: "juniper",
            sessionReference: spoofedJobLink,
            records: [chat],
            tasks: tasks
        )
        guard case .runResult(let route) = destination else {
            Issue.record("Expected runResult route")
            return
        }
        #expect(route.runID == "local-opaque-run-id")
        #expect(route.taskID == nil)
        #expect(route.originChatSessionID == nil)
    }

    @Test func deliveryNotificationStillOpensItsChat() {
        let deliveryDetail = BighelpManagedEventDetail(
            eventId: "grant-1:ccc",
            eventType: "scheduled.completed",
            profile: "juniper",
            sessionId: "20261020_090000_ab12cd",
            turnId: "delivery.abc123",
            occurredAt: 1_761_030_000,
            agent: .init(id: "juniper", name: "Juniper", avatarSha256: String(repeating: "a", count: 64)),
            content: .init(kind: "scheduled", text: "Reminder sent from chat")
        )
        #expect(BighelpScheduledAlertLinks.isDeliveryNotification(turnID: deliveryDetail.turnId))
        #expect(!BighelpScheduledAlertLinks.isDeliveryNotification(turnID: "cron-turn-1"))

        let destination = BighelpScheduledAlertLinks.resolveScheduledRun(
            eventDetail: deliveryDetail,
            eventType: "scheduled.completed",
            profileIDHint: "juniper",
            sessionReference: reference("juniper", "20261020_090000_ab12cd"),
            records: [chat],
            tasks: tasks
        )
        #expect(destination == .deliveryChat(profileID: "juniper", storedSessionID: "20261020_090000_ab12cd"))
    }

    @Test func unavailableVerifiedEventShowsClearRunFallbackWithTaskLink() {
        let jobLink = reference("juniper", "scheduled.job.a1b2c3d4e5f6")
        let destination = BighelpScheduledAlertLinks.resolveScheduledRun(
            eventDetail: nil,
            eventType: "scheduled.failed",
            profileIDHint: "juniper",
            sessionReference: jobLink,
            records: [chat],
            tasks: tasks
        )
        guard case .runResult(let route) = destination else {
            Issue.record("Expected unavailable runResult route")
            return
        }
        #expect(route.runID == nil)
        #expect(route.taskID == "a1b2c3d4e5f6")
        #expect(route.statusHint == .failed)
        #expect(route.unavailableReason != nil)
        #expect(route.showsTaskLink)
    }

    @Test func unverifiedEventNeverOpensSavedChatFromPushHint() {
        let directChatRef = reference("juniper", "20261020_090000_ab12cd")
        let destination = BighelpScheduledAlertLinks.resolveScheduledRun(
            eventDetail: nil,
            eventType: "scheduled.completed",
            profileIDHint: "juniper",
            sessionReference: directChatRef,
            fallbackPreviewHint: "Untrusted push preview",
            records: [chat],
            tasks: tasks
        )
        guard case .runResult(let route) = destination else {
            Issue.record("Expected unavailable runResult route, never an unverified deliveryChat")
            return
        }
        #expect(route.runID == nil)
        #expect(route.fallbackPreview == nil)
        #expect(route.originChatSessionID == nil)
        #expect(route.unavailableReason != nil)
    }

    @Test func matchesUniqueCronRunIDAndRejectsAmbiguousPrefixes() {
        let distinct: [ScheduledTask] = [
            .fixture(id: "morning-brief", agentID: "juniper", name: "Morning brief"),
            .fixture(id: "nightly-review", agentID: "juniper", name: "Nightly review"),
            .fixture(id: "morning-brief", agentID: "atlas", name: "Atlas brief"),
        ]
        #expect(BighelpScheduledAlertLinks.task(
            forCronRunID: "cron_morning-brief_1744876800",
            profileID: "juniper",
            in: distinct
        )?.id == "morning-brief")
        #expect(BighelpScheduledAlertLinks.task(
            forCronRunID: "cron_output:morning-brief:1744876800",
            profileID: "juniper",
            in: distinct
        )?.id == "morning-brief")
        #expect(BighelpScheduledAlertLinks.task(
            forCronRunID: "cron_morning-brief_1744876800",
            profileID: "unknown",
            in: distinct
        ) == nil)

        // Overlapping prefix where longer task was deleted: shorter "brief" cannot steal
        // "cron_brief_daily_1744876800" because "daily_1744876800" is not a valid timestamp suffix.
        let shorterOnly: [ScheduledTask] = [
            .fixture(id: "brief", agentID: "juniper", name: "Brief"),
        ]
        #expect(BighelpScheduledAlertLinks.task(
            forCronRunID: "cron_brief_daily_1744876800",
            profileID: "juniper",
            in: shorterOnly
        ) == nil)

        // Shorter "brief" also cannot steal a deleted numeric-suffix task's run or an arbitrary "run-..." suffix.
        #expect(BighelpScheduledAlertLinks.task(
            forCronRunID: "cron_brief_2026_1744876800",
            profileID: "juniper",
            in: shorterOnly
        ) == nil)
        #expect(BighelpScheduledAlertLinks.task(
            forCronRunID: "cron_brief_run-1",
            profileID: "juniper",
            in: shorterOnly
        ) == nil)

        // When both tasks exist, only "brief_daily" or "brief_2026" has a valid Hermes timestamp suffix.
        let distinctSuffixes: [ScheduledTask] = [
            .fixture(id: "brief", agentID: "juniper", name: "Brief"),
            .fixture(id: "brief_daily", agentID: "juniper", name: "Daily brief"),
            .fixture(id: "brief_2026", agentID: "juniper", name: "Brief 2026"),
        ]
        #expect(BighelpScheduledAlertLinks.task(
            forCronRunID: "cron_brief_daily_1744876800",
            profileID: "juniper",
            in: distinctSuffixes
        )?.id == "brief_daily")
        #expect(BighelpScheduledAlertLinks.task(
            forCronRunID: "cron_brief_2026_1744876800",
            profileID: "juniper",
            in: distinctSuffixes
        )?.id == "brief_2026")
    }

    @Test func classifiesOnlyExplicitMissingEventPluginErrorsAsUnavailable() {
        #expect(BighelpScheduledAlertLinks.isAuthoritativeMissingEvent(
            DirectHostNotificationError.rejected(status: 404, code: "notification_event_unknown")
        ))
        #expect(BighelpScheduledAlertLinks.isAuthoritativeMissingEvent(
            DirectHostNotificationError.rejected(status: 404, code: "notification_session_unknown")
        ))
        #expect(BighelpScheduledAlertLinks.isAuthoritativeMissingEvent(
            DirectHostNotificationError.rejected(status: 404, code: "notification_session_unavailable")
        ))
        #expect(BighelpScheduledAlertLinks.isAuthoritativeMissingEvent(
            DirectHostNotificationError.rejected(status: 410, code: "gone")
        ))
        #expect(BighelpScheduledAlertLinks.isAuthoritativeMissingEvent(
            DirectHostNotificationError.rejected(status: 404, code: "event_not_found")
        ))
        #expect(BighelpScheduledAlertLinks.isAuthoritativeMissingEvent(
            DirectHostNotificationError.rejected(status: 404, code: "event_expired")
        ))
        // Inactive grant / revoked credentials on HTTP 410 or enrollment 404 are NOT expired/deleted runs.
        #expect(!BighelpScheduledAlertLinks.isAuthoritativeMissingEvent(
            DirectHostNotificationError.rejected(status: 410, code: "notification_grant_inactive")
        ))
        #expect(!BighelpScheduledAlertLinks.isAuthoritativeMissingEvent(
            DirectHostNotificationError.rejected(status: 410, code: "notification_credentials_revoked")
        ))
        #expect(!BighelpScheduledAlertLinks.isAuthoritativeMissingEvent(
            DirectHostNotificationError.rejected(status: 404, code: "enrollment_not_found")
        ))
        #expect(!BighelpScheduledAlertLinks.isAuthoritativeMissingEvent(
            DirectHostNotificationError.rejected(status: 404, code: "not_found")
        ))
    }
}
