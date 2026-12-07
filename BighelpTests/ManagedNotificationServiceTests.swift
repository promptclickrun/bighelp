import BuzzKit
import CryptoKit
import Foundation
import Testing
import UserNotifications
@testable import Bighelp

@MainActor struct ManagedNotificationServiceTests {
    /// Sign-up with the notification service used to pass URLSession's and the Worker's errors
    /// straight up, where they all read "Couldn't confirm setup" (#443).
    @Test(arguments: [
        (URLError(.notConnectedToInternet), BighelpNotificationErrorCode.offline),
        (URLError(.cannotFindHost), .serviceUnreachable),
        (URLError(.timedOut), .serviceTimedOut),
        (URLError(.serverCertificateUntrusted), .serviceInsecure),
    ])
    func signUpThatCantReachTheServiceSaysSo(error: URLError, expected: BighelpNotificationErrorCode) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.identityVault.value = .none
        fixture.transport.bootstrapError = error
        await #expect(throws: BighelpNotificationSetupFailure(expected, step: .serviceSignUp,
                                                              kind: .network(error.errorCode), state: .outcomeUnknown)) {
            _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        }
        #expect(fixture.provider.identifiedDeviceIDs.isEmpty, "Nothing past sign-up ran")
    }

    @Test(arguments: [
        (409, "notification_bootstrap_conflict", BighelpNotificationErrorCode.signUpKeyConflict, 1),
        (429, "notification_bootstrap_rate_limited", .signUpRateLimited, 1),
        // A stale sign-up is made fresh and sent once more before it counts as a wrong clock.
        (401, "notification_bootstrap_stale", .signUpClockWrong, 2),
        (503, "notification_bootstrap_rate_unavailable", .signUpUnavailable, 1),
        (500, "internal_error", .serviceProblem, 1),
    ])
    func signUpRefusalsKeepTheServicesReason(status: Int, serverCode: String, expected: BighelpNotificationErrorCode,
                                             attempts: Int) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.identityVault.value = .none
        fixture.transport.bootstrapRefusal = (status, serverCode)
        do {
            _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
            Issue.record("A refused sign-up must stop setup")
        } catch let failure as BighelpNotificationSetupFailure {
            #expect(failure.code == expected)
            #expect(failure.step == .serviceSignUp)
            #expect(failure.kind == .service(status: status, code: serverCode))
        }
        #expect(fixture.transport.bootstrapAttempts == attempts)
    }

    /// Each piece of a streaming answer is an event. With nobody listening, an event must not read
    /// the saved identity (the Keychain, on a phone).
    @Test func anEventNobodyListensForReadsNothing() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let event = DirectHermesEvent(type: "message.delta", sessionID: "runtime", payload: [:], sequence: nil)
        let before = fixture.identityVault.loads
        await fixture.service.receive(host: fixture.host, event: event)
        #expect(fixture.identityVault.loads == before)
        var heard = 0
        fixture.service.nativeEventObserver = { _, _ in heard += 1 }
        await fixture.service.receive(host: fixture.host, event: event)
        #expect(heard == 1 && fixture.identityVault.loads > before)
    }

    @Test func theComputersOwnRefusalNamesIt() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.hostAPI.enrollRejection = .rejected(status: 503, code: "notification_service_unavailable")
        do {
            _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
            Issue.record("A refused claim must stop setup")
        } catch let failure as BighelpNotificationSetupFailure {
            #expect(failure.code == .computerCannotReachService)
            #expect(failure.step == .computerEnroll)
            #expect(failure.state == .outcomeUnknown)
        }
    }

    @Test func anOfflineComputerIsNamedAtItsCheck() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.hostAPI.offline = true
        do {
            _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
            Issue.record("An offline computer must stop setup")
        } catch let failure as BighelpNotificationSetupFailure {
            #expect(failure.code == .computerNotConnected)
            #expect(failure.step == .computerCheck)
            #expect(failure.state == .notConnected)
        }
    }

    @Test func turnOffDeletesHostServiceAndDeviceDataLeavingNothingBehind() async throws {
        let fixture = try Fixture(notificationDeviceID: UUID().uuidString.lowercased())
        defer { fixture.cleanup() }
        fixture.hostAPI.sealedAlerts = true
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let grant = try #require(fixture.account.grant?.grantId)
        let installation = try fixture.service.credentials(for: fixture.host).deviceID
        #expect(try fixture.sealedKeys.load() != nil)
        #expect(try !fixture.sealedSenders.load().isEmpty)
        #expect(fixture.service.hasNotificationData)

        var steps: [BighelpNotificationTurnOffStep] = []
        let result = try await fixture.service.turnOffNotifications { steps.append($0) }

        #expect(result.unreachableHosts.isEmpty)
        #expect(steps == [.hosts, .service, .device])
        #expect(fixture.hostAPI.removedGrants == [grant], "The host deletes its copy")
        #expect(fixture.account.grant?.state == "revoked")
        #expect(fixture.transport.revokedInstallations == [installation],
                "Revoking the installation makes the Worker delete the BuzzKit subscriber")
        #expect(fixture.provider.retirements == 1, "BuzzKit's own identity is retired")
        #expect(fixture.identityVault.value == .none)
        #expect(fixture.ledger.enrollments.isEmpty && fixture.ledger.activities.isEmpty)
        #expect(try fixture.sealedKeys.load() == nil, "The sealed-alert key is gone")
        #expect(try fixture.sealedSenders.load().isEmpty, "Pinned host keys are gone")
        #expect(fixture.host.notificationBinding == nil)
        #expect(fixture.host.notificationState == .notConfigured)
        #expect(!fixture.service.turnOffPending)
        #expect(!fixture.service.hasNotificationData)
        #expect(fixture.service.hostsAwaitingCleanup.isEmpty)
        let reloaded = try BighelpManagedNotificationLedger(root: fixture.root.appending(path: "ledger"))
        #expect(reloaded.enrollments.isEmpty, "Nothing comes back after relaunch")
    }

    /// A setup stuck on a saved grant for the computer's earlier notification key (it read
    /// as a changed sign-in, and checking again never cleared it) sets up fresh after Set
    /// Up Again, which clears that computer on every side and leaves the rest alone.
    @Test func setUpAgainClearsAStuckComputerOnEverySide() async throws {
        let fixture = try Fixture(notificationDeviceID: UUID().uuidString.lowercased())
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let grant = try #require(fixture.account.grant)
        var record = try #require(fixture.ledger.enrollments.first)
        record.grant = BighelpManagedGrant(grantId: grant.grantId, instanceId: grant.instanceId, hostKeyId: "earlier-key",
            hostPublicKey: grant.hostPublicKey, authorizationEpoch: grant.authorizationEpoch, profile: grant.profile,
            eventTypes: grant.eventTypes, createdAt: grant.createdAt, expiresAt: grant.expiresAt, revision: grant.revision,
            provider: grant.provider, subscriberScope: grant.subscriberScope, state: grant.state)
        try fixture.ledger.save(record)
        do {
            _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
            Issue.record("A grant for the computer's earlier key must stop setup")
        } catch let failure as BighelpNotificationSetupFailure {
            #expect(failure.code == .computerKeyChanged, "Not a changed sign-in: the computer's key changed")
            #expect(failure.step == .serviceGrant)
            #expect(failure.state == .signInChanged, "Where setup stands is what it always was")
            #expect(!failure.canRetry && failure.message.hasSuffix("Use Set Up Again."))
        }

        await fixture.service.resetHost(fixture.host)

        #expect(fixture.hostAPI.removedGrants == [grant.grantId], "The computer deletes its copy")
        #expect(fixture.account.grant?.state == "revoked", "The notification service revokes the grant")
        #expect(fixture.ledger.enrollments.isEmpty, "This device forgets it")
        #expect(fixture.host.notificationState == .notConfigured)
        #expect(fixture.host.notificationBinding == nil)
        #expect(fixture.identityVault.value != .none, "The device keeps its identity for other computers")

        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        #expect(fixture.account.grant?.state == "active")
    }

    @Test func turnOffFinishesWithAnOfflineHostAndRemovesItsCopyLater() async throws {
        let fixture = try Fixture(notificationDeviceID: UUID().uuidString.lowercased())
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let grant = try #require(fixture.account.grant?.grantId)
        fixture.hostAPI.offline = true

        let result = try await fixture.service.turnOffNotifications()

        #expect(result.unreachableHosts == ["Host"])
        #expect(fixture.account.grant?.state == "revoked", "The offline host can't send anything")
        #expect(fixture.transport.revokedInstallations.count == 1)
        #expect(fixture.identityVault.value == .none)
        #expect(fixture.service.hostsAwaitingCleanup == ["Host"])
        #expect(fixture.service.hasNotificationData)

        fixture.hostAPI.offline = false
        #expect(await fixture.service.retryPendingHostCleanups().isEmpty)
        #expect(fixture.hostAPI.removedGrants == [grant])
        #expect(fixture.service.hostsAwaitingCleanup.isEmpty)
        #expect(!fixture.service.hasNotificationData)
    }

    @Test func turnOffThatTheServiceDidNotConfirmNeverReidentifiesAndCanFinish() async throws {
        let fixture = try Fixture(notificationDeviceID: UUID().uuidString.lowercased())
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        fixture.transport.installationRevokeFails = true

        await #expect(throws: (any Error).self) { try await fixture.service.turnOffNotifications() }
        #expect(fixture.service.turnOffPending)
        #expect(fixture.identityVault.value != .none, "Kept to sign the retry")
        let identifications = fixture.provider.identifiedDeviceIDs.count
        _ = try await fixture.service.refreshNotificationIdentity()
        #expect(fixture.provider.identifiedDeviceIDs.count == identifications,
                "Launch recovery must not identify BuzzKit again mid turn-off")

        fixture.transport.installationRevokeFails = false
        _ = try await fixture.service.turnOffNotifications()
        #expect(!fixture.service.turnOffPending)
        #expect(fixture.identityVault.value == .none)
        #expect(!fixture.service.hasNotificationData)
    }

    @Test func notificationsTurnOnAgainFromScratchAfterTurnOff() async throws {
        let original = UUID().uuidString.lowercased()
        let fixture = try Fixture(notificationDeviceID: original)
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        _ = try await fixture.service.turnOffNotifications()

        let result = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })

        guard case .enabled = result else {
            Issue.record("Notifications did not turn on again")
            return
        }
        let renewed = try #require(fixture.host.notificationBinding?.deviceID)
        #expect(renewed != original, "A brand-new notification installation")
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.enabled == true)
        #expect(fixture.account.grant?.state == "active")
    }

    @Test func refreshUsesReadOnlyProviderStatusWhileEnrollmentRequiresCurrentRegistrationReadback() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.refreshNotificationRuntime()
        #expect(fixture.provider.registrationRequirements == [false])
        #expect(fixture.provider.registrations == 0)
        #expect(fixture.account.postBodies.isEmpty)
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        #expect(fixture.provider.registrationRequirements == [false, true])
        #expect(fixture.provider.registrations == 1)
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.enabled == true)
    }

    @Test func enrollmentUsesTheDedicatedNotificationInstallationWithoutAnAccountBinding() async throws {
        let fixture = try Fixture(notificationDeviceID: "fixture-notification-installation")
        defer { fixture.cleanup() }

        let result = try await fixture.service.enroll(
            host: fixture.host,
            connection: fixture.connection,
            isCurrent: { true }
        )

        guard case .enabled = result else {
            Issue.record("Linked host enrollment did not enable")
            return
        }
        #expect(fixture.host.notificationBinding?.deviceID == "fixture-notification-installation")
        #expect(fixture.host.notificationScope != fixture.host.accountScope)
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.accountID
                == "fixture-notification-installation")
        #expect(fixture.bindingRequests == 0, "The retired Bighelp account is never bound")
    }

    @Test func explicitSetupReplacesRevokedProviderIdentityAndCompletesEnrollment() async throws {
        let original = UUID().uuidString.lowercased()
        let fixture = try Fixture(notificationDeviceID: original)
        defer { fixture.cleanup() }
        fixture.provider.identifyErrors = [
            BighelpManagedNotificationSetupError(
                stage: .providerIdentity,
                code: "notification_credentials_revoked"
            ),
        ]

        let result = try await fixture.service.enroll(
            host: fixture.host,
            connection: fixture.connection,
            isCurrent: { true }
        )

        guard case .enabled = result else {
            Issue.record("Enrollment did not recover the revoked provider identity")
            return
        }
        #expect(fixture.provider.identifiedDeviceIDs.count == 2)
        #expect(fixture.provider.identifiedDeviceIDs[0] == original)
        #expect(fixture.provider.identifiedDeviceIDs[1] != original)
        #expect(fixture.host.notificationBinding?.deviceID == fixture.provider.identifiedDeviceIDs[1])
    }

    @Test func currentSubscriptionReadbackFailurePreventsGrantAndLedgerEnablement() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.provider.readinessError = DirectHermesError.invalidResponse

        do {
            _ = try await fixture.service.enroll(
                host: fixture.host,
                connection: fixture.connection,
                isCurrent: { true }
            )
            Issue.record("Enrollment must require provider confirmation of the current subscription")
        } catch let failure as BighelpNotificationSetupFailure {
            #expect(failure.provider?.stage == .providerReadiness)
            #expect(failure.step == .pushCheck)
            #expect(failure.code == .serviceAnswerUnreadable)
        }

        #expect(fixture.provider.registrations == 1)
        #expect(fixture.provider.registrationRequirements == [true])
        #expect(fixture.account.postBodies.isEmpty)
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.enabled != true)
        #expect(!fixture.hostAPI.sawPinnedClaim)
    }

    @Test func deniedPermissionStopsBeforeRegistrationOrHostMutation() async throws {
        let fixture = try Fixture(permissionGranted: false)
        defer { fixture.cleanup() }
        do {
            _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
            Issue.record("Denied permission must stop setup")
        } catch let failure as BighelpNotificationSetupFailure {
            #expect(failure.provider?.stage == .notificationPermission)
            #expect(failure.code == .permissionOff && failure.step == .permission)
        }
        #expect(fixture.provider.registrations == 0)
        #expect(fixture.account.postBodies.isEmpty)
        #expect(!fixture.hostAPI.sawPinnedClaim)
    }

    @Test func notificationCompositionRecoversAndInstallsHooksOnlyOnce() throws {
        let fixture = try Fixture(independent: true)
        defer { fixture.cleanup() }
        var apnsInstalls = 0
        var openInstalls = 0
        var attempts = 0
        let composition = BighelpManagedNotificationComposition(
            isFixture: false, registry: fixture.registry,
            applicationHooks: .init(installAPNSToken: { _ in apnsInstalls += 1 },
                                    installAPNSFailure: { _ in },
                                    installWake: { _ in },
                                    installManagedOpen: { _ in openInstalls += 1 }),
            makeIntegration: {
                attempts += 1
                if attempts == 1 { throw DirectHermesError.secureStorageUnavailable }
                return BighelpManagedNotificationIntegration(service: fixture.service)
            }
        )
        #expect(composition.service == nil)
        #expect(fixture.registry.notificationSetup != nil)
        #expect(composition.loadFailureKind == .protectedStorageUnavailable)
        #expect(composition.retryAfterProtectedDataBecomesAvailable())
        #expect(composition.service === fixture.service)
        #expect(fixture.registry.notificationSetupError == nil)
        for _ in 0..<4 { #expect(composition.retryAfterForeground()) }
        #expect(attempts == 2)
        #expect(composition.rootHookInstallationCount == 1)
        #expect(apnsInstalls == 1 && openInstalls == 1)
        let owner = try #require(composition.captureOwner())
        fixture.registry.bind(deviceID: "replacement-account", authorizationEpoch: 2)
        #expect(composition.isCurrent(owner), "Link identity changes do not retire an independent host")
        fixture.registry.useLinkedWorkspace()
        #expect(!composition.isCurrent(owner))
    }

    @Test func revokedCredentialsRetryReidentifiesWithFreshCredentials() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.provider.identifyErrors = [
            BighelpManagedNotificationSetupError(stage: .providerIdentity, code: "notification_credentials_revoked")
        ]
        let result = try await fixture.service.enroll(
            host: fixture.host, connection: fixture.connection, isCurrent: { true })
        guard case .enabled = result else {
            Issue.record("Enrollment must succeed after the revoked-credential retry")
            return
        }
        #expect(fixture.provider.identifiedDeviceIDs.count == 2,
                "The first identify must fail revoked, the retry must identify with replacement credentials")
        #expect(Set(fixture.provider.identifiedDeviceIDs).count == 2,
                "The retry must use fresh credentials, not the revoked ones")
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.enabled == true)
    }

    @Test func notificationCompositionInstallsLinkWakeAndFailureHooks() async throws {
        let fixture = try Fixture(independent: true)
        defer { fixture.cleanup() }
        var wakeHandler: BighelpLinkWakeCenter.Handler?
        var failureHandler: BighelpAPNSTokenHookCenter.FailureHandler?
        let composition = BighelpManagedNotificationComposition(
            isFixture: false, registry: fixture.registry,
            applicationHooks: .init(
                installAPNSToken: { _ in },
                installAPNSFailure: { failureHandler = $0 },
                installWake: { wakeHandler = $0 },
                installManagedOpen: { _ in }),
            makeIntegration: { BighelpManagedNotificationIntegration(service: fixture.service) }
        )
        #expect(composition.rootHookInstallationCount == 1)
        #expect(failureHandler != nil,
                "The APNs failure hook must be installed so didFailToRegister reaches the runtime")
        let handler = try #require(wakeHandler, "The Link wake handler must be installed")
        // Route a real wake payload through the center: a handled wake must no
        // longer report .failed.
        let center = BighelpLinkWakeCenter()
        center.install(handler)
        let result = await center.receive([
            "aps": ["content-available": 1],
            "loopdy_link": ["version": 2, "type": "wake", "frameId": "fixture_frame_0001"]
        ])
        #expect(result == .noData)
    }

    @Test func wakeDuringRealProviderRegistrationDoesNotReidentifyEnrollment() async throws {
        let sdk = WakeSDK()
        let runtime = BighelpBuzzKitRuntime(testingSDK: sdk)
        let fixture = try Fixture(independent: true, providerOverride: runtime)
        defer { fixture.cleanup() }
        fixture.service.activityRuntime = BighelpManagedNativeActivityRuntime(
            service: fixture.service, environment: .sandbox, topic: "app.loopdy.mobile")
        var wake: BighelpLinkWakeCenter.Handler?
        let composition = BighelpManagedNotificationComposition(
            isFixture: false, registry: fixture.registry,
            applicationHooks: .init(installAPNSToken: { _ in }, installAPNSFailure: { _ in },
                installWake: { wake = $0 }, installManagedOpen: { _ in }),
            makeIntegration: { BighelpManagedNotificationIntegration(service: fixture.service) })
        let handler = try #require(wake)
        sdk.onRegister = {
            runtime.noteAPNSToken(Data([1, 2]))
            let hasNewData = try await handler()
            #expect(hasNewData == false)
        }
        let result = try await composition.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        guard case .enabled = result else { Issue.record("Wake interrupted explicit enrollment"); return }
        #expect(sdk.identifications == 1, "A wake cannot reset the in-flight provider generation")
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.enabled == true)
    }

    /// iOS asks for notification permission in the middle of setup. Tapping Allow brings bighelp
    /// back to the foreground, and the foreground refresh must not identify again: that resets the
    /// provider and cancels the device registration setup is waiting on ("Couldn't confirm setup"
    /// after a reinstall, which asks for permission again).
    @Test func returningFromThePermissionPromptDoesNotCancelEnrollment() async throws {
        let sdk = WakeSDK()
        let runtime = BighelpBuzzKitRuntime(testingSDK: sdk)
        let fixture = try Fixture(independent: true, providerOverride: runtime)
        defer { fixture.cleanup() }
        fixture.service.activityRuntime = BighelpManagedNativeActivityRuntime(
            service: fixture.service, environment: .sandbox, topic: "app.loopdy.mobile")
        let composition = BighelpManagedNotificationComposition(
            isFixture: false, registry: fixture.registry,
            applicationHooks: .init(installAPNSToken: { _ in }, installAPNSFailure: { _ in },
                installWake: { _ in }, installManagedOpen: { _ in }),
            makeIntegration: { BighelpManagedNotificationIntegration(service: fixture.service) })
        sdk.onRegister = {
            await composition.recoverForeground { true }
            runtime.noteAPNSToken(Data([1, 2]))
        }
        let result = try await composition.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        guard case .enabled = result else { Issue.record("Coming back to the app interrupted setup"); return }
        #expect(sdk.identifications == 1, "Only setup identifies while it runs")
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.enabled == true)
    }

    @Test func failedNotificationCompositionHasBoundedAutomaticAndExplicitRetry() async throws {
        let fixture = try Fixture(independent: true)
        defer { fixture.cleanup() }
        let composition = BighelpManagedNotificationComposition(
            isFixture: false, registry: fixture.registry,
            maximumAutomaticAttempts: 3,
            applicationHooks: .init(installAPNSToken: { _ in }, installAPNSFailure: { _ in },
                                    installWake: { _ in }, installManagedOpen: { _ in }),
            makeIntegration: { throw DirectHermesError.savedConnectionInvalid }
        )
        for _ in 0..<5 { _ = composition.retryAfterForeground() }
        #expect(composition.constructionAttemptCount == 3)
        #expect(composition.loadFailureKind == .savedStateRejected)
        await #expect(throws: (any Error).self) {
            _ = try await composition.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        }
        #expect(composition.constructionAttemptCount == 4)
        #expect(composition.service == nil)
        #expect(fixture.account.requests.isEmpty)
        #expect(fixture.ledger.enrollments.isEmpty)
    }

    /// Hermes leaves every Bot Chat out of `session.list`, so a tap that looked its chat up there
    /// said "unavailable" every time in Bots mode (#571). The tap hands the shell its exact chat.
    @Test func liveActivityTapOpensItsChatWithoutListingTheHost() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        fixture.service.activityRuntime = BighelpManagedNativeActivityRuntime(service: fixture.service,
            driver: NativeActivityDriver(), environment: .sandbox, topic: "app.loopdy.mobile",
            now: { Date(timeIntervalSince1970: 1_800_000_100) })
        let owner = try fixture.saveActivityOwner(storedSessionID: "bot-chat")
        let opens = BighelpExternalSessionOpenCenter()
        try fixture.service.openActivity(opaqueSessionID: owner.opaqueSessionID, opens: opens)
        #expect(opens.pending?.target == .stored(hostID: fixture.host.id, profileID: "default", storedSessionID: "bot-chat"))
    }

    /// The tap on a card of another computer selects it, and tells the shell it did, so the shell
    /// waits for that computer before it prepares the chat. On the computer in use there is
    /// nothing to wait for.
    @Test(arguments: [false, true])
    func liveActivityTapSaysWhetherItSwitchedComputers(switches: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        fixture.service.activityRuntime = BighelpManagedNativeActivityRuntime(service: fixture.service,
            driver: NativeActivityDriver(), environment: .sandbox, topic: "app.loopdy.mobile",
            now: { Date(timeIntervalSince1970: 1_800_000_100) })
        let owner = try fixture.saveActivityOwner(storedSessionID: "bot-chat")
        if switches { fixture.registry.select(nil) }
        let opens = BighelpExternalSessionOpenCenter()
        try fixture.service.openActivity(opaqueSessionID: owner.opaqueSessionID, opens: opens)
        #expect(fixture.registry.selectedHostID == fixture.host.id)
        let expected: BighelpExternalSessionOpen.HostSwitch? = switches ? BighelpExternalSessionOpen.HostSwitch(from: nil) : nil
        #expect(opens.pending?.switchedHost == expected)
    }

    /// A link alone never picks a computer or a chat: a card this phone no longer owns, or one
    /// whose computer isn't in bighelp, opens nothing.
    @Test(arguments: [false, true])
    func liveActivityTapWithoutItsOwnerOpensNothing(retired: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        fixture.service.activityRuntime = BighelpManagedNativeActivityRuntime(service: fixture.service,
            driver: NativeActivityDriver(), environment: .sandbox, topic: "app.loopdy.mobile",
            now: { Date(timeIntervalSince1970: 1_800_000_100) })
        let owner = try fixture.saveActivityOwner(storedSessionID: "bot-chat",
            hostConnectionID: retired ? nil : UUID().uuidString, retired: retired)
        let opens = BighelpExternalSessionOpenCenter()
        #expect(throws: (any Error).self) {
            try fixture.service.openActivity(opaqueSessionID: owner.opaqueSessionID, opens: opens)
        }
        #expect(opens.pending == nil)
    }

    @Test func activityStartsBeforeSlowWorkSnapshotAndFailedStartRetries() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let driver = NativeActivityDriver()
        let runtime = BighelpManagedNativeActivityRuntime(service: fixture.service, driver: driver,
            environment: .sandbox, topic: "app.loopdy.mobile", now: { Date(timeIntervalSince1970: 1_800_000_100) })
        fixture.service.activityRuntime = runtime
        let client = try DirectHermesConversationClient(rpc: UnenrolledChatRPC(), hostIdentity: fixture.host.principalIdentity,
            profile: "default", runtimeID: "runtime", storedID: "saved", title: "Chat", epoch: "epoch",
            drafts: .init(root: fixture.root.appending(path: "drafts")))
        defer { client.suspend() }
        let model = ChatModel(conversationID: client.conversationID, client: client, initialItems: [])
        client.model = model
        let chat = DirectHermesChat(id: "saved", client: client, model: model)
        fixture.hostAPI.holdWorkSnapshot = true
        client.receive(.init(type: "message.start", sessionID: "runtime", payload: [:], sequence: 1))
        BighelpManagedActivityBridge.bind(service: fixture.service, host: fixture.host, chat: chat)
        for _ in 0..<1_000 where fixture.hostAPI.workContinuation == nil { await Task.yield() }
        #expect(fixture.hostAPI.workContinuation != nil)
        #expect(driver.starts == 1, "ActivityKit must run before the suspended network read")
        fixture.hostAPI.workContinuation?.resume(); fixture.hostAPI.workContinuation = nil
        client.suspend()
        await runtime.resetForAccountBoundary()

        driver.refuseStart = true
        let event = ChatActivityEvent(eventID: "work", sessionID: client.conversationID, turnID: "retry-turn",
            kind: .reasoning, lifecycle: .running, title: "Working", summary: nil, detail: nil, occurredAt: 1_800_000_100)
        try await runtime.receive(host: fixture.host, chat: chat, event: event, canonicalHostTurnID: nil)
        #expect(driver.starts == 1)
        driver.refuseStart = false
        try await runtime.receive(host: fixture.host, chat: chat, event: event, canonicalHostTurnID: nil)
        #expect(driver.starts == 2)
        await runtime.resetForAccountBoundary()
    }

    /// The phone asks which work a turn is the moment the turn starts. The computer learns of the turn a
    /// little later, at its first model request, so that first answer can name no work. Asked only once,
    /// the card then stayed this phone's for the whole turn: no update with bighelp away, and no detail.
    @Test(arguments: [1, Int.max])
    func aTurnTheComputerHadNotSeenYetIsAskedAboutAgain(knownAfterReads: Int) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let runtime = BighelpManagedNativeActivityRuntime(service: fixture.service, driver: NativeActivityDriver(),
            environment: .sandbox, topic: "app.loopdy.mobile", now: { Date(timeIntervalSince1970: 1_800_000_100) })
        fixture.service.activityRuntime = runtime
        let client = try DirectHermesConversationClient(rpc: UnenrolledChatRPC(), hostIdentity: fixture.host.principalIdentity,
            profile: "default", runtimeID: "runtime", storedID: "saved", title: "Chat", epoch: "epoch",
            drafts: .init(root: fixture.root.appending(path: "drafts")))
        defer { client.suspend() }
        let model = ChatModel(conversationID: client.conversationID, client: client, initialItems: [])
        client.model = model
        fixture.hostAPI.runningWorkAfterReads = knownAfterReads
        client.receive(.init(type: "message.start", sessionID: "runtime", payload: [:], sequence: 1))
        let waits: [Duration] = [.milliseconds(5), .milliseconds(5), .milliseconds(5)]
        BighelpManagedActivityBridge.bind(service: fixture.service, host: fixture.host,
            chat: DirectHermesChat(id: "saved", client: client, model: model), snapshotRetryWaits: waits)
        let known = knownAfterReads < Int.max
        func settled() -> Bool {
            known ? fixture.ledger.activities.contains { $0.canonicalTurnID == "canonical-turn" && !$0.retired }
                : fixture.hostAPI.workReads > waits.count
        }
        for _ in 0..<400 where !settled() { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(40))
        if known {
            #expect(fixture.ledger.activities.contains { $0.canonicalTurnID == "canonical-turn" && !$0.retired },
                    "The card goes to the computer's turn once the computer knows it")
            #expect(fixture.hostAPI.workReads == 2, "It stops asking once the turn is known")
        } else {
            #expect(fixture.hostAPI.workReads == 1 + waits.count, "It asks a few more times, then stops")
            #expect(!fixture.ledger.activities.contains { $0.canonicalTurnID != nil })
        }
        client.suspend()
        await runtime.resetForAccountBoundary()
    }

    /// iOS starts a Live Activity only for an app in front, and a turn with a file starts once the file
    /// is up, often after the person left: that turn got no card. Armed at Send (T3 Code's playbook), the
    /// card exists, and the turn's row takes the armed row's place as an update.
    @Test(arguments: [true, false])
    func aTurnThatStartsInTheBackgroundJoinsTheCardArmedAtSend(armed: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let system = NativeActivityDriver()
        var infos: [String: BighelpActivitySessionInfo] = [:]
        let group = BighelpActivityGroupDriver(underlying: system, loadInfos: { infos }, saveInfos: { infos = $0 })
        let runtime = BighelpManagedNativeActivityRuntime(service: fixture.service, driver: group,
            environment: .sandbox, topic: "app.loopdy.mobile", now: { Date(timeIntervalSince1970: 1_800_000_100) })
        fixture.service.activityRuntime = runtime
        let client = try DirectHermesConversationClient(rpc: UnenrolledChatRPC(), hostIdentity: fixture.host.principalIdentity,
            profile: "default", runtimeID: "runtime", storedID: "saved", title: "Chat", epoch: "epoch",
            drafts: .init(root: fixture.root.appending(path: "drafts")))
        defer { client.suspend() }
        let model = ChatModel(conversationID: client.conversationID, client: client, initialItems: [])
        client.model = model
        let chat = DirectHermesChat(id: "saved", client: client, model: model)

        if armed { runtime.arm(host: fixture.host, chat: chat) }
        #expect(system.starts == (armed ? 1 : 0))
        // Now bighelp is in the background, where ActivityKit starts nothing.
        system.refuseStart = true
        let event = ChatActivityEvent(eventID: "work", sessionID: client.conversationID, turnID: "turn",
            kind: .reasoning, lifecycle: .running, title: "Working", summary: nil, detail: nil, occurredAt: 1_800_000_100)
        try await runtime.receive(host: fixture.host, chat: chat, event: event, canonicalHostTurnID: nil)
        for _ in 0..<200 { await Task.yield() }

        let cards = system.existingActivities()
        #expect(cards.count == (armed ? 1 : 0))
        if armed {
            let rows = try #require(cards.first?.state.sessions)
            #expect(rows.count == 1, "The turn's row took the armed row's place")
            #expect(rows.first?.state.currentAction != "Sending your message")
        }
        await runtime.resetForAccountBoundary()
    }

    @Test func endedSharedCardRecreatesStillRunningWorkAndNextTurnStartsBeforeSnapshot() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let system = NativeActivityDriver()
        var infos: [String: BighelpActivitySessionInfo] = [:]
        let group = BighelpActivityGroupDriver(underlying: system, loadInfos: { infos }, saveInfos: { infos = $0 })
        let runtime = BighelpManagedNativeActivityRuntime(service: fixture.service, driver: group,
            environment: .sandbox, topic: "app.loopdy.mobile", now: { Date(timeIntervalSince1970: 1_800_000_100) })
        let client = try DirectHermesConversationClient(rpc: UnenrolledChatRPC(), hostIdentity: fixture.host.principalIdentity,
            profile: "default", runtimeID: "runtime", storedID: "saved", title: "Chat", epoch: "epoch",
            drafts: .init(root: fixture.root.appending(path: "drafts")))
        defer { client.suspend() }
        let model = ChatModel(conversationID: client.conversationID, client: client, initialItems: [])
        client.model = model
        let chat = DirectHermesChat(id: "saved", client: client, model: model)
        client.receive(.init(type: "message.start", sessionID: "runtime", payload: [:], sequence: 1))
        let firstTurn = client.projection.turnID
        func event(_ turn: String) -> ChatActivityEvent {
            .init(eventID: "start-" + turn, sessionID: client.conversationID, turnID: turn,
                kind: .reasoning, lifecycle: .running, title: "Working", summary: nil, detail: nil, occurredAt: 1_800_000_100)
        }
        try await runtime.receive(host: fixture.host, chat: chat, event: event(firstTurn), canonicalHostTurnID: nil)
        let grant = try #require(fixture.ledger.record(host: fixture.host, profile: "default")?.grant)
        let promoted = try await runtime.promote(host: fixture.host, chat: chat, localTurn: firstTurn,
            snapshot: .init(version: 1, grantId: grant.grantId, work: .init(profile: "default", sessionId: "saved",
                turnId: "canonical-first", phase: .thinking, activeSubagentCount: 0, terminal: false,
                outcome: nil, observedAt: 1_800_000_100)))
        #expect(promoted)
        let firstOwner = try #require(fixture.ledger.activities.first)
        let completedTool = ChatActivityEvent(eventID: "finished-tool", sessionID: client.conversationID,
            turnID: firstTurn, kind: .tool, lifecycle: .succeeded, title: "Tool finished", summary: nil,
            detail: nil, occurredAt: 1_800_000_100)
        try await runtime.receive(host: fixture.host, chat: chat, event: completedTool, canonicalHostTurnID: nil)
        // The server ended its known group while this local row awaited registration.
        system.snapshots.removeAll()
        await runtime.flushPendingOperations()
        #expect(system.starts == 2)
        #expect(system.snapshots.count == 1)
        #expect(fixture.ledger.activity(firstOwner.relayActivityID)?.retired == true)
        let restored = try #require(fixture.ledger.activities.first { !$0.retired })
        #expect(restored.canonicalTurnID == "canonical-first")
        #expect(restored.nativeActivityID != firstOwner.nativeActivityID)

        client.receive(.init(type: "message.start", sessionID: "runtime", payload: [:], sequence: 2))
        let secondSegment = client.projection.turnID
        // This segment's snapshot failed, so only its admitted local event arrives.
        try await runtime.receive(host: fixture.host, chat: chat, event: event(secondSegment), canonicalHostTurnID: nil)
        client.receive(.init(type: "session.info", sessionID: "runtime", payload: ["running": .boolean(false)], sequence: 3))
        try await runtime.finish(host: fixture.host, profile: "default", storedSessionID: "saved",
                                 originalLocalTurnID: secondSegment, outcome: .succeeded)
        client.receive(.init(type: "message.start", sessionID: "runtime", payload: [:], sequence: 4))
        let nextTurn = client.projection.turnID
        #expect(nextTurn != firstTurn)
        // Remote completion for the previous canonical work has not arrived.
        try await runtime.receive(host: fixture.host, chat: chat, event: event(nextTurn), canonicalHostTurnID: nil)
        let next = try #require(fixture.ledger.activities.first { !$0.retired })
        #expect(next.nativeActivityID != restored.nativeActivityID)
        #expect(next.localTurnID == nextTurn)
        #expect(next.canonicalTurnID == nil)
        #expect(system.starts == 2, "The accepted next turn reuses the one still-active physical card")
        await runtime.resetForAccountBoundary()
    }

    // MARK: Live Activity recovery

    /// A pending revoke for a card the service never stored (it refused the registration) is the
    /// service's 404, not a failure to keep retrying.
    @Test func aRevokeTheServiceNeverStoredClearsWithoutBlockingRecovery() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let runtime = makeLiveActivityRuntime(fixture, system: TokenSystemDriver())
        let owner = try fixture.saveActivityOwner(storedSessionID: "chat-a", nativeID: Fixture.rowID())
        try fixture.savePendingRevocation(for: owner)

        try await runtime.recover(host: fixture.host)

        #expect(fixture.account.rowDeletes == [owner.relayActivityID])
        #expect(fixture.ledger.activity(owner.relayActivityID)?.retired == true)
        #expect(try fixture.service.activityKeys.load(owner.relayActivityID) == nil)
        // Nothing is left to retry at the next foreground.
        try await runtime.recover(host: fixture.host)
        #expect(fixture.account.rowDeletes.count == 1)
    }

    @Test(arguments: [(409, "notification_activity_conflict"), (500, "internal_error"), (404, "notification_grant_unknown")])
    func anyOtherAnswerKeepsTheRevocationPending(status: Int, code: String) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let runtime = makeLiveActivityRuntime(fixture, system: TokenSystemDriver())
        let owner = try fixture.saveActivityOwner(storedSessionID: "chat-a", nativeID: Fixture.rowID())
        try fixture.savePendingRevocation(for: owner)
        fixture.account.rowDeleteAnswers = [(status, code)]

        await #expect(throws: BighelpLinkAPIError.requestFailed(status: status, code: code)) {
            try await runtime.recover(host: fixture.host)
        }

        #expect(fixture.ledger.activity(owner.relayActivityID)?.retired == false)
        #expect(try fixture.service.activityKeys.load(owner.relayActivityID)?.pendingRevocationBody != nil)
    }

    /// The first revoke the service refuses with a 500 used to end recovery for every owner after it.
    @Test func oneOwnersFailedRevokeDoesNotStopTheOthers() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let runtime = makeLiveActivityRuntime(fixture, system: TokenSystemDriver())
        var owners: [BighelpManagedActivityOwner] = []
        for chat in ["chat-a", "chat-b", "chat-c"] {
            let owner = try fixture.saveActivityOwner(storedSessionID: chat, nativeID: Fixture.rowID())
            try fixture.savePendingRevocation(for: owner)
            owners.append(owner)
        }
        // Whichever owner recovery meets first gets the 500; the others are answered 404 like the service does.
        fixture.account.rowDeleteAnswers = [(500, "internal_error")]

        await #expect(throws: BighelpLinkAPIError.requestFailed(status: 500, code: "internal_error")) {
            try await runtime.recover(host: fixture.host)
        }

        #expect(fixture.account.rowDeletes.count == 3)
        #expect(owners.filter { fixture.ledger.activity($0.relayActivityID)?.retired == true }.count == 2)
        let stuck = owners.filter { fixture.ledger.activity($0.relayActivityID)?.retired == false }
        #expect(stuck.count == 1)
        #expect(try fixture.service.activityKeys.load(#require(stuck.first).relayActivityID)?.pendingRevocationBody != nil)
    }

    /// Registration retries and card repair live in the flush that comes after recovery. A stuck revoke
    /// is still reported, but not before the flush has run.
    @Test func registrationRetriesRunAfterRecoveryEvenWhenARevokeKeepsFailing() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let system = TokenSystemDriver()
        let runtime = makeLiveActivityRuntime(fixture, system: system)
        fixture.service.activityRuntime = runtime
        fixture.account.rowRegistrationRefusal = (400, "notification_request_invalid")
        let card = try await startPromotedCard(fixture, runtime)
        let putsBefore = fixture.account.rowPuts
        #expect(putsBefore >= 1)
        let stuck = try fixture.saveActivityOwner(storedSessionID: "chat-stuck", nativeID: Fixture.rowID())
        try fixture.savePendingRevocation(for: stuck)
        fixture.account.rowDeleteAnswers = [(500, "internal_error")]

        let integration = BighelpManagedNotificationIntegration(service: fixture.service)
        await #expect(throws: BighelpLinkAPIError.requestFailed(status: 500, code: "internal_error")) {
            try await integration.hooks.recoverWake { true }
        }

        #expect(fixture.account.rowPuts > putsBefore, "the flush retried the card's registration")
        #expect(fixture.ledger.activity(stuck.relayActivityID)?.retired == false)
        withExtendedLifetime(card) {}
        await runtime.resetForAccountBoundary()
    }

    /// The service refused the registration (the old rowId mismatch answered 400): it holds nothing for
    /// the card and can never update it, so the phone keeps it current and ends it.
    @Test func aRefusedRegistrationDoesNotFreezeTheLocalCard() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let system = TokenSystemDriver()
        let runtime = makeLiveActivityRuntime(fixture, system: system)
        fixture.account.rowRegistrationRefusal = (400, "notification_request_invalid")
        let card = try await startPromotedCard(fixture, runtime)

        let owner = try #require(fixture.ledger.activities.first)
        #expect(fixture.account.rowPuts >= 1)
        #expect(owner.remoteOwned == false)
        #expect(try fixture.service.activityKeys.load(owner.relayActivityID)?.registrationConfirmed == false)

        let updatesBefore = system.updates
        try await runtime.receive(host: fixture.host, chat: card.chat, event: card.event(.reasoning, .running),
            canonicalHostTurnID: nil)
        #expect(system.updates > updatesBefore, "the card still follows the chat")
        #expect(system.ends == 0)

        try await runtime.finish(host: fixture.host, profile: "default", storedSessionID: "saved",
            originalLocalTurnID: card.turn, outcome: .succeeded)
        #expect(system.ends == 1, "the card ends normally instead of staying on the Lock Screen")
        await runtime.resetForAccountBoundary()
    }

    /// The first registration is the only one whose refusal means "the service holds nothing". A later
    /// revision (a token rotation) refused leaves the service holding the earlier one, still pushing to
    /// the card, so the phone must not write it too. 401 and 403 say the session or grant is gone, not
    /// that the card is unwanted.
    @Test(arguments: [(true, 409), (true, 400), (true, 403), (false, 401), (false, 403)])
    func onlyAFirstRegistrationRefusedForGoodGivesTheCardBack(confirmedFirst: Bool, status: Int) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let grant = try #require(fixture.ledger.record(host: fixture.host, profile: "default")?.grant)
        let owner = try fixture.saveActivityOwner(storedSessionID: "chat-a", nativeID: Fixture.rowID(),
            canonicalTurnID: "canonical-turn")
        let reference = BighelpLinkBase64URL.encode(Data(SHA256.hash(data: Data(owner.opaqueSessionID.utf8))))
        if confirmedFirst {
            // Revision 1 was accepted and confirmed; the token then rotated.
            try fixture.service.activityKeys.save(BighelpManagedActivityRequest(owner: owner,
                registrationBody: Data("{}".utf8), coordinatorReference: reference, pushToken: "abcd", revision: 1,
                timestamp: 1_800_000_000, leaseExpires: 1_800_000_900, pendingRevocationBody: nil,
                registrationConfirmed: true))
        }
        let registrar = try BighelpManagedLiveActivityRegistrar(service: fixture.service, host: fixture.host,
            grant: grant, environment: .sandbox, topic: "app.loopdy.mobile")
        fixture.account.rowRegistrationRefusal = (status, "refused")

        await #expect(throws: BighelpLinkAPIError.requestFailed(status: status, code: "refused")) {
            try await registrar.register(.init(activityID: owner.relayActivityID, sessionReference: reference,
                pushToken: "abcd", revision: confirmedFirst ? 2 : 1, timestamp: 1_800_000_050, leaseExpires: 1_800_000_950))
        }

        #expect(fixture.account.rowPuts == 1)
        #expect(fixture.ledger.activity(owner.relayActivityID)?.remoteOwned == true)
        let system = TokenSystemDriver()
        let driver = BighelpManagedActivityDriver(underlying: system, ledger: fixture.ledger,
            activityKeys: fixture.service.activityKeys, host: fixture.host, grantID: grant.grantId, profile: "default",
            sessionID: "chat-a", localTurnID: "turn", canonicalTurnID: "canonical-turn", firstObservedAt: 1_800_000_100)
        #expect(driver.registrationRefused == false)
        await driver.update(id: owner.nativeActivityID, state: .initial(agentName: "Agent", timestamp: 1_800_000_100))
        await driver.end(id: owner.nativeActivityID, state: .initial(agentName: "Agent", timestamp: 1_800_000_100))
        #expect(system.updates == 0 && system.ends == 0, "the service still owns the card")
    }

    /// An outage or a lost reply may mean the service took the registration: that card stays the
    /// service's, as before.
    @Test(arguments: [(503, "internal_error"), (429, "notification_rate_limited"), (408, "request_timeout")])
    func anOutageKeepsTheCardWithTheService(status: Int, code: String) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let system = TokenSystemDriver()
        let runtime = makeLiveActivityRuntime(fixture, system: system)
        fixture.account.rowRegistrationRefusal = (status, code)
        let card = try await startPromotedCard(fixture, runtime)

        let owner = try #require(fixture.ledger.activities.first)
        #expect(owner.remoteOwned == true)
        let updatesBefore = system.updates
        try await runtime.receive(host: fixture.host, chat: card.chat, event: card.event(.reasoning, .running),
            canonicalHostTurnID: nil)
        try await runtime.finish(host: fixture.host, profile: "default", storedSessionID: "saved",
            originalLocalTurnID: card.turn, outcome: .succeeded)
        #expect(system.updates == updatesBefore)
        #expect(system.ends == 0)
        await runtime.resetForAccountBoundary()
    }

    /// The service's 404 for a card it never stored, as the phone's request code reads it off the wire.
    @Test func theServicesUnknownActivityAnswerReadsAsA404WithItsCode() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let credentials = try fixture.service.credentials(for: fixture.host)
        let transport = UnknownActivityTransport()
        let broker = BighelpNotificationBrokerClient(transport: transport)
        let grant = try #require(fixture.ledger.record(host: fixture.host, profile: "default")?.grant)
        let path = BighelpManagedNotificationService.root + "/\(grant.grantId)/live-activities/activity_unknown"

        await #expect(throws: BighelpLinkAPIError.requestFailed(status: 404, code: "notification_activity_unknown")) {
            _ = try await broker.managedNotificationRequest(path: path, method: "DELETE",
                body: Data(#"{"version":2,"revision":2,"timestamp":1800000100}"#.utf8), credentials: credentials)
        }
        #expect(transport.methods == ["DELETE"])
    }

    @MainActor private final class UnknownActivityTransport: BighelpLinkHTTPTransport {
        private(set) var methods: [String] = []
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            methods.append(request.httpMethod ?? "")
            let url = try #require(request.url)
            // The service's JSON error shape: {version, error: {code, message}}.
            let body = Data(#"{"version":1,"error":{"code":"notification_activity_unknown","message":"notification_activity_unknown"}}"#.utf8)
            return (body, try #require(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)))
        }
    }

    /// A chat whose running turn started a shared card and was promoted to the host's turn, so the card
    /// asks the service to register it.
    @MainActor private struct PromotedCard {
        let chat: DirectHermesChat
        let client: DirectHermesConversationClient
        let turn: String
        func event(_ kind: ChatActivityKind, _ lifecycle: ChatActivityLifecycle) -> ChatActivityEvent {
            .init(eventID: "event-\(UUID().uuidString)", sessionID: client.conversationID, turnID: turn,
                kind: kind, lifecycle: lifecycle, title: "Working", summary: nil, detail: nil, occurredAt: 1_800_000_100)
        }
    }

    private func makeLiveActivityRuntime(_ fixture: Fixture, system: TokenSystemDriver) -> BighelpManagedNativeActivityRuntime {
        var infos: [String: BighelpActivitySessionInfo] = [:]
        let group = BighelpActivityGroupDriver(underlying: system, loadInfos: { infos }, saveInfos: { infos = $0 })
        return BighelpManagedNativeActivityRuntime(service: fixture.service, driver: group,
            environment: .sandbox, topic: "app.loopdy.mobile", now: { Date(timeIntervalSince1970: 1_800_000_100) })
    }

    private func startPromotedCard(_ fixture: Fixture, _ runtime: BighelpManagedNativeActivityRuntime) async throws -> PromotedCard {
        let client = try DirectHermesConversationClient(rpc: UnenrolledChatRPC(), hostIdentity: fixture.host.principalIdentity,
            profile: "default", runtimeID: "runtime", storedID: "saved", title: "Chat", epoch: "epoch",
            drafts: .init(root: fixture.root.appending(path: "drafts")))
        let model = ChatModel(conversationID: client.conversationID, client: client, initialItems: [])
        client.model = model
        let chat = DirectHermesChat(id: "saved", client: client, model: model)
        client.receive(.init(type: "message.start", sessionID: "runtime", payload: [:], sequence: 1))
        let card = PromotedCard(chat: chat, client: client, turn: client.projection.turnID)
        try await runtime.receive(host: fixture.host, chat: chat, event: card.event(.reasoning, .running), canonicalHostTurnID: nil)
        let grant = try #require(fixture.ledger.record(host: fixture.host, profile: "default")?.grant)
        let promoted = try await runtime.promote(host: fixture.host, chat: chat, localTurn: card.turn,
            snapshot: .init(version: 1, grantId: grant.grantId, work: .init(profile: "default", sessionId: "saved",
                turnId: "canonical-turn", phase: .thinking, activeSubagentCount: 0, terminal: false,
                outcome: nil, observedAt: 1_800_000_100)))
        #expect(promoted)
        return card
    }

    /// A phone with push tokens, so a started card registers the way a real one does.
    @MainActor private final class TokenSystemDriver: BighelpLiveActivityDriving {
        var starts = 0, updates = 0, ends = 0
        var snapshots: [String: BighelpLiveActivitySnapshot] = [:]
        func existingActivities() -> [BighelpLiveActivitySnapshot] { Array(snapshots.values) }
        func start(attributes: LoopdySessionActivityAttributes, state: LoopdySessionActivityAttributes.ContentState) throws -> String {
            starts += 1
            let id = UUID().uuidString
            snapshots[id] = .init(nativeActivityID: id, attributes: attributes, state: state, pushToken: Data([0xab, 0xcd]))
            return id
        }
        func update(id: String, state: LoopdySessionActivityAttributes.ContentState) async {
            guard let old = snapshots[id] else { return }
            updates += 1
            snapshots[id] = .init(nativeActivityID: id, attributes: old.attributes, state: state, pushToken: old.pushToken)
        }
        func end(id: String, state: LoopdySessionActivityAttributes.ContentState) async { ends += 1; snapshots[id] = nil }
        func currentPushToken(id: String) -> Data? { snapshots[id]?.pushToken }
        func pushTokenUpdates(id: String) -> AsyncStream<Data> { AsyncStream { $0.finish() } }
    }

    @MainActor private final class NativeActivityDriver: BighelpLiveActivityDriving {
        var starts = 0
        var refuseStart = false
        var snapshots: [String: BighelpLiveActivitySnapshot] = [:]
        func existingActivities() -> [BighelpLiveActivitySnapshot] { Array(snapshots.values) }
        func start(attributes: LoopdySessionActivityAttributes, state: LoopdySessionActivityAttributes.ContentState) throws -> String {
            if refuseStart { throw DirectHermesError.notConnected }
            starts += 1
            let id = UUID().uuidString
            snapshots[id] = .init(nativeActivityID: id, attributes: attributes, state: state, pushToken: nil)
            return id
        }
        func update(id: String, state: LoopdySessionActivityAttributes.ContentState) async {
            guard let old = snapshots[id] else { return }
            snapshots[id] = .init(nativeActivityID: id, attributes: old.attributes, state: state, pushToken: nil)
        }
        func end(id: String, state: LoopdySessionActivityAttributes.ContentState) async { snapshots[id] = nil }
        func currentPushToken(id: String) -> Data? { nil }
        func pushTokenUpdates(id: String) -> AsyncStream<Data> { AsyncStream { $0.finish() } }
    }

    @Test func openingChatBeforeNotificationOptInIsANoOp() async throws {
        let fixture = try Fixture(independent: true)
        defer { fixture.cleanup() }
        #expect(throws: (any Error).self) { try fixture.service.credentials(for: fixture.host) }
        let rpc = UnenrolledChatRPC()
        let client = try DirectHermesConversationClient(rpc: rpc, hostIdentity: fixture.host.principalIdentity,
            profile: "default", runtimeID: "runtime", storedID: "saved", title: "Chat", epoch: "epoch",
            drafts: .init(root: fixture.root.appending(path: "drafts")))
        defer { client.suspend() }
        let model = ChatModel(conversationID: "saved", client: client)
        let chat = DirectHermesChat(id: "saved", client: client, model: model)
        try await fixture.service.onChatOpened(host: fixture.host, chat: chat)
        #expect(fixture.account.requests.isEmpty)
        #expect(rpc.requests.isEmpty)
        #expect(fixture.registry.notificationSetupError == nil)
    }

    @MainActor private final class UnenrolledChatRPC: DirectHermesRPC {
        var onEvent: ((DirectHermesEvent) -> Void)?
        var requests: [String] = []
        func request(_ method: String, params: [String: BighelpJSONValue]) async throws -> BighelpJSONValue {
            requests.append(method)
            throw DirectHermesError.invalidResponse
        }
        func disconnect() async {}
    }

    @Test func explicitNotificationEnrollmentNeverChangesIndependentChatAuthority() async throws {
        let fixture = try Fixture(independent: true)
        defer { fixture.cleanup() }
        let selected = fixture.registry.selectedHostID
        let generation = fixture.registry.generation
        #expect(throws: (any Error).self) { try fixture.service.credentials(for: fixture.host) }
        #expect(fixture.account.requests.isEmpty)
        let result = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        guard case .enabled = result else { Issue.record("Optional enrollment failed"); return }
        let updated = try #require(fixture.registry.selectedHost)
        #expect(updated.accountID == nil)
        #expect(fixture.registry.accountID == nil)
        #expect(fixture.registry.connectionMode == .independent)
        #expect(fixture.registry.selectedHostID == selected)
        #expect(fixture.registry.generation == generation)
        #expect(fixture.ledger.record(host: updated, profile: "default")?.enabled == true)
        fixture.service.retireForAccountBoundary()
        #expect(fixture.registry.selectedHostID == selected)
        #expect(fixture.registry.connectionMode == .independent)
    }
    @Test func enrollmentPersistsGrantBeforeClaimAndVerifiesReadbackWithoutLinkChat() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let result = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        guard case .enabled = result else { Issue.record("Enrollment not enabled"); return }
        #expect(fixture.hostAPI.sawPinnedClaim)
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.enabled == true)
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.grant?.eventTypes == ManagedNotificationValidation.eventTypes.sorted())
        #expect(fixture.account.postBodies.count == 1)
        #expect(!fixture.account.requests.contains { $0.contains("socket") || $0.contains("pairing") })
    }

    @Test func settingsEnrollsSecondaryProfilesWithoutOpeningAChat() async throws {
        let fixture = try Fixture(enrollmentProfiles: ["default", "second", "second"])
        defer { fixture.cleanup() }
        fixture.hostAPI.peerChatPreference = true
        let result = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        #expect(result == .enabled)
        #expect(fixture.account.postBodies.count == 2)
        var grants = Set<String>()
        for profile in ["default", "second"] {
            let record = try #require(fixture.ledger.record(host: fixture.host, profile: profile))
            let grant = try #require(record.grant)
            #expect(record.enabled && grant.profile == profile && record.subscriptions.isEmpty)
            grants.insert(grant.grantId)
        }
        #expect(grants.count == 2)
        #expect(fixture.ledger.record(host: fixture.host, profile: "second")?.peerChatsAlert == BighelpPeerChatAlerts.isOn)
    }

    @Test func settingsRefreshesStaleRosterAndEnrollsAnAgentAddedDuringSetup() async throws {
        var listed = ["default"], refreshes = 0
        let fixture = try Fixture(refreshProfiles: {
            refreshes += 1
            if refreshes == 1 { listed.append("after-connection") }
            if refreshes == 2 { listed.append("during-setup") }
        }, readProfiles: { listed })
        defer { fixture.cleanup() }
        let result = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        #expect(result == .enabled && refreshes == 3)
        #expect(fixture.account.postBodies.count == 3)
        for profile in listed { #expect(fixture.ledger.record(host: fixture.host, profile: profile)?.enabled == true) }
    }

    @Test func removalAfterEnrollmentRevokesOnlyTheNewSecondaryGrant() async throws {
        var listed = ["default", "second"], refreshes = 0
        let fixture = try Fixture(refreshProfiles: {
            refreshes += 1
            if refreshes == 2 { listed = ["default"] }
        }, readProfiles: { listed })
        defer { fixture.cleanup() }
        await #expect(throws: (any Error).self) {
            _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        }
        let record = try #require(fixture.ledger.record(host: fixture.host, profile: "second"))
        #expect(!record.enabled && !record.revokePending && record.grant?.state == "revoked")
        #expect(fixture.account.grant?.profile == "second" && fixture.account.grant?.state == "revoked")
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.enabled == true)
    }

    @Test func removedProfileDoesNotInheritSettingsEnrollment() async throws {
        var reads = 0
        let fixture = try Fixture(readProfiles: {
            reads += 1
            return reads == 1 ? ["default", "second"] : ["default"]
        })
        defer { fixture.cleanup() }
        await #expect(throws: (any Error).self) {
            _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        }
        #expect(fixture.account.postBodies.count == 1)
        #expect(fixture.ledger.record(host: fixture.host, profile: "second") == nil)
    }

    @Test func approvalCapableHostRequestsAndPinsExplicitApprovalAuthority() async throws {
        let fixture = try Fixture(approvalSupported: true)
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let body = try #require(fixture.account.postBodies.first)
        let intent = try JSONDecoder().decode(BighelpManagedGrantIntent.self, from: body)
        #expect(Set(intent.eventTypes) == ManagedNotificationValidation.eventTypes)
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.grant?.eventTypes.contains("approval.required") == true)
    }

    @Test func addingHostCapabilityDoesNotUpgradeExistingGrant() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        fixture.hostAPI.supportedEvents.append("future.unknown")
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        #expect(fixture.account.postBodies.count == 1)
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.grant?.eventTypes == ManagedNotificationValidation.eventTypes.sorted())
    }

    @Test func partialHostCapabilitiesCannotClaimFullNotificationReadiness() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.hostAPI.supportedEvents = ["session.completed", "session.failed"]
        let result = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        guard case .prerequisitesRequired = result else { Issue.record("Partial host cannot enroll all categories"); return }
        #expect(fixture.account.postBodies.isEmpty)
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.enabled != true)
    }

    @Test func cloudCannotExpandApprovalBeyondRequestedAuthority() async throws {
        let fixture = try Fixture(approvalSupported: true)
        defer { fixture.cleanup() }
        fixture.account.eventTypesOverride = ManagedNotificationValidation.eventTypes.sorted() + ["private.unsupported"]
        do {
            _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
            Issue.record("Expanded grant must be rejected")
        } catch {}
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.grant == nil)
    }

    /// Notifications are set up per agent: the computer keeps a journal for each, and an agent's
    /// replies alert only through a grant in its own. With them on for the agent in use, opening
    /// another agent's chat sets that agent up, through its own routes, and subscribes the chat.
    @Test func openingAnotherAgentsChatSetsThatAgentUp() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        // The phone's saved sign-in for the computer, as a connected phone has it.
        try fixture.registry.credentialVault(for: fixture.host).save(fixture.connection)
        let client = try DirectHermesConversationClient(rpc: IdleRPC(), hostIdentity: fixture.host.principalIdentity,
            profile: "meddy", runtimeID: "runtime", storedID: "stored", title: "Fixture", epoch: "epoch",
            drafts: DirectHermesDraftStore(root: fixture.root.appending(path: "drafts")))
        let model = ChatModel(conversationID: client.conversationID, client: client, initialItems: [])
        client.model = model
        try await fixture.service.onChatOpened(host: fixture.host, chat: DirectHermesChat(id: client.conversationID, client: client, model: model))
        let meddy = try #require(fixture.ledger.record(host: fixture.host, profile: "meddy"))
        #expect(meddy.enabled)
        #expect(meddy.grant?.profile == "meddy")
        #expect(meddy.subscriptions.contains("stored"))
        #expect(fixture.hostAPI.profiles.contains("meddy"))
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.enabled == true)
    }

    /// A computer that dropped this phone's grant left the phone believing it was set up, and
    /// nothing alerted until someone tapped Set Up Again. The phone now notices and sets up again.
    @Test func aComputerThatDroppedThePhonesSetupIsSetUpAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        try fixture.registry.credentialVault(for: fixture.host).save(fixture.connection)
        let grant = try #require(fixture.ledger.record(host: fixture.host, profile: "default")?.grant?.grantId)
        fixture.hostAPI.droppedGrants = [grant]

        #expect(await fixture.service.repairIfDropped(host: fixture.host))

        #expect(fixture.hostAPI.removedGrants.contains(grant))
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.enabled == true)
        #expect(fixture.registry.hosts.first { $0.id == fixture.host.id }?.notificationState == .enabled)
        // A setup the computer still holds is left alone, and checks wait an hour.
        #expect(await fixture.service.repairIfDropped(host: fixture.host) == false)
    }

    @Test func aComputerThatStillHoldsTheSetupIsLeftAlone() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        try fixture.registry.credentialVault(for: fixture.host).save(fixture.connection)
        let grant = fixture.ledger.record(host: fixture.host, profile: "default")?.grant

        #expect(await fixture.service.repairIfDropped(host: fixture.host, force: true) == false)

        #expect(fixture.hostAPI.removedGrants.isEmpty)
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.grant == grant)
    }

    @Test func firstChatSubscribesBeforeLazyProducersHaveRun() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.hostAPI.producerLoaded = false
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let client = try DirectHermesConversationClient(rpc: IdleRPC(), hostIdentity: fixture.host.principalIdentity,
            profile: "default", runtimeID: "runtime", storedID: "stored", title: "Fixture", epoch: "epoch",
            drafts: DirectHermesDraftStore(root: fixture.root.appending(path: "drafts")))
        let model = ChatModel(conversationID: client.conversationID, client: client, initialItems: [])
        client.model = model
        try await fixture.service.onChatOpened(host: fixture.host, chat: DirectHermesChat(id: client.conversationID, client: client, model: model))
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.subscriptions.contains("stored") == true)
    }

    /// Peer chats (agents talking to each other) alert only when this phone turned them on: the
    /// choice reaches the host when a chat opens, once, and again only when it changes.
    @Test func peerChatChoiceReachesTheHostOnceAndWhenItChanges() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: BighelpPeerChatAlerts.key)
        defer { defaults.set(previous, forKey: BighelpPeerChatAlerts.key) }
        defaults.set(false, forKey: BighelpPeerChatAlerts.key)
        fixture.hostAPI.peerChatPreference = true
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let client = try DirectHermesConversationClient(rpc: IdleRPC(), hostIdentity: fixture.host.principalIdentity,
            profile: "default", runtimeID: "runtime", storedID: "stored", title: "Fixture", epoch: "epoch",
            drafts: DirectHermesDraftStore(root: fixture.root.appending(path: "drafts")))
        let model = ChatModel(conversationID: client.conversationID, client: client, initialItems: [])
        client.model = model
        let chat = DirectHermesChat(id: client.conversationID, client: client, model: model)

        try await fixture.service.onChatOpened(host: fixture.host, chat: chat)
        try await fixture.service.onChatOpened(host: fixture.host, chat: chat)
        #expect(fixture.hostAPI.peerChatPuts == [false], "Sent once")
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.peerChatsAlert == false)

        defaults.set(true, forKey: BighelpPeerChatAlerts.key)
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.peerChatPuts == [false, true], "Turning it on reaches the host at once")
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.peerChatsAlert == true)
    }

    /// Workflow alert switches go with Peer chats, only to computers whose plugin has them.
    @Test func workflowAlertChoicesReachComputersThatHaveThem() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let defaults = UserDefaults.standard
        let keys = [BighelpPeerChatAlerts.key] + BighelpWorkflowAlerts.Kind.allCases.map(\.key)
        let previous = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) } }
        for key in keys { defaults.removeObject(forKey: key) }
        fixture.hostAPI.peerChatPreference = true
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })

        // An older plugin: only Peer chats goes.
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.workflowPuts.isEmpty)

        fixture.hostAPI.workflowPreference = true
        defaults.set(false, forKey: BighelpWorkflowAlerts.Kind.succeeded.key)
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.workflowPuts == [["needsYou": true, "succeeded": false, "failed": true, "cancelled": true]])
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.workflowAlertsSent?["succeeded"] == false)
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.workflowPuts.count == 1, "Sent only when it changes")
    }

    /// Scheduled tasks, Deliveries and Group chats go with Peer chats, only to computers whose plugin has
    /// them, and again only when one changes.
    @Test func alertKindsReachComputersThatHaveThem() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let defaults = UserDefaults.standard
        let keys = [BighelpPeerChatAlerts.key] + BighelpAlertKinds.Kind.allCases.map(\.key)
        let previous = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) } }
        for key in keys { defaults.removeObject(forKey: key) }
        fixture.hostAPI.peerChatPreference = true
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })

        // An older plugin: the kinds don't go.
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.kindPuts.isEmpty)

        fixture.hostAPI.kindsPreference = true
        defaults.set(false, forKey: BighelpAlertKinds.Kind.deliveries.key)
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.kindPuts == [["scheduledTasks": true, "deliveries": false, "groupChats": true]])
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.alertKindsSent?["deliveries"] == false)
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.kindPuts.count == 1, "Sent only when it changes")
        defaults.set(false, forKey: BighelpAlertKinds.Kind.groupChats.key)
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.kindPuts.last == ["scheduledTasks": true, "deliveries": false, "groupChats": false])
    }

    /// Scheduled tasks and Deliveries share one push topic: it stays on while either switch is, and with
    /// it off both read as off, so turning one on turns on only that one.
    @Test func scheduledTasksAndDeliveriesShareTheirTopic() {
        let off = BighelpAlertKinds.switching(.deliveries, on: false, topicOn: true, scheduledTasks: true, deliveries: true)
        #expect(off == (scheduledTasks: true, deliveries: false, topicOn: true))
        let bothOff = BighelpAlertKinds.switching(.scheduledTasks, on: false, topicOn: true,
                                                  scheduledTasks: true, deliveries: false)
        #expect(bothOff == (scheduledTasks: false, deliveries: false, topicOn: false))
        // The topic was off (set elsewhere) while both switches still say on: only the one turned on goes on.
        let one = BighelpAlertKinds.switching(.deliveries, on: true, topicOn: false, scheduledTasks: true, deliveries: true)
        #expect(one == (scheduledTasks: false, deliveries: true, topicOn: true))
    }

    /// A scheduled task's alert names the job's chat or the job only for phones that open those
    /// links (#181). The phone says so once, and only to computers whose plugin has it.
    @Test func scheduledLinksReachComputersThatHaveThem() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let defaults = UserDefaults.standard
        let keys = [BighelpPeerChatAlerts.key] + BighelpWorkflowAlerts.Kind.allCases.map(\.key)
        let previous = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) } }
        for key in keys { defaults.removeObject(forKey: key) }
        fixture.hostAPI.peerChatPreference = true
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })

        // An older plugin refuses the field, so it never goes there.
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.peerChatPuts == [false])
        #expect(fixture.hostAPI.scheduledLinkPuts.isEmpty)

        fixture.hostAPI.scheduledLinksPreference = true
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.scheduledLinkPuts == [true])
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.scheduledLinksGrantID
            == fixture.account.grant?.grantId)
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.scheduledLinkPuts == [true], "Sent once")
    }

    /// Channels: the device's rules go only to computers whose plugin has them, once, and again
    /// only when they change. The Choose list comes from what each computer reports.
    @Test func channelRulesReachComputersThatHaveThem() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let defaults = UserDefaults.standard
        let keys = [BighelpPeerChatAlerts.key, BighelpChannelAlerts.modeKey, BighelpChannelAlerts.otherKey,
                    BighelpChannelAlerts.choicesKey] + BighelpWorkflowAlerts.Kind.allCases.map(\.key)
        let previous = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) } }
        for key in keys { defaults.removeObject(forKey: key) }
        fixture.hostAPI.peerChatPreference = true
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })

        // An older plugin never gets the field, and lists no channels.
        defaults.set(BighelpChannelAlerts.Mode.bighelp.rawValue, forKey: BighelpChannelAlerts.modeKey)
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.channelPuts.isEmpty)
        #expect(await fixture.service.notificationChannels().isEmpty)
        #expect(fixture.hostAPI.channelListReads == 0)

        fixture.hostAPI.channelsPreference = true
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.channelPuts == [.init(other: false, choices: [:])], "Only Bighelp")
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.channelAlertsSent
            == .init(other: false, choices: [:]))
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.channelPuts.count == 1, "Sent only when it changes")

        defaults.set(BighelpChannelAlerts.Mode.choose.rawValue, forKey: BighelpChannelAlerts.modeKey)
        defaults.set(false, forKey: BighelpChannelAlerts.otherKey)
        defaults.set(BighelpChannelAlerts.json(["imsg": false, "telegram": true]), forKey: BighelpChannelAlerts.choicesKey)
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.channelPuts.last == .init(other: false, choices: ["imsg": false, "telegram": true]))

        defaults.set(BighelpChannelAlerts.Mode.all.rawValue, forKey: BighelpChannelAlerts.modeKey)
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.channelPuts.last == .init(other: true, choices: [:]), "All channels goes back")

        fixture.hostAPI.reportedChannels = [["id": "telegram", "name": "Telegram"], ["id": "imsg", "name": "iMessage"],
                                            ["id": "bighelp", "name": "bighelp"], ["id": "Bad Name", "name": "Nope"]]
        #expect(await fixture.service.notificationChannels().map(\.id) == ["imsg", "telegram"],
                "By name, without Bighelp or names that aren't channels")
    }

    /// Quiet Hours go to the computer when notifications turn on, again only when they change,
    /// and again when the device is in another time zone.
    @Test func quietHoursReachTheComputerOnEnrollmentAndWhenTheyChange() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.hostAPI.quietHoursSupported = true
        var night = BighelpQuietHours(enabled: true, startMinute: 22 * 60, endMinute: 7 * 60)
        night.save(fixture.defaults)
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let grant = try #require(fixture.account.grant?.grantId)
        let zone = BighelpQuietHours.timeZoneID()
        #expect(fixture.hostAPI.quietHoursPuts == [night.body(grantID: grant, timeZone: zone)], "Sent on enrollment")
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.quietHoursSent
            == .init(quietHours: night, timeZone: zone))

        #expect(await fixture.service.applyQuietHours() == BighelpQuietHoursSyncResult())
        #expect(fixture.hostAPI.quietHoursPuts.count == 1, "Unchanged: not sent again")

        night.startMinute = 23 * 60
        night.save(fixture.defaults)
        #expect(await fixture.service.applyQuietHours().note == nil)
        #expect(fixture.hostAPI.quietHoursPuts.last == night.body(grantID: grant, timeZone: zone), "Sent on change")

        night.enabled = false
        night.save(fixture.defaults)
        _ = await fixture.service.applyQuietHours()
        #expect(fixture.hostAPI.quietHoursPuts.last?["enabled"] == .boolean(false), "Turning it off reaches the computer")

        var record = try #require(fixture.ledger.record(host: fixture.host, profile: "default"))
        record.quietHoursSent = .init(quietHours: night, timeZone: zone == "Asia/Tokyo" ? "Europe/Berlin" : "Asia/Tokyo")
        try fixture.ledger.save(record)
        _ = await fixture.service.applyQuietHours()
        #expect(fixture.hostAPI.quietHoursPuts.count == 4, "Another time zone: sent again")
        #expect(fixture.hostAPI.quietHoursPuts.last?["timeZone"] == .string(zone))
    }

    @Test func aComputerWithAnOlderPluginIsNamedForAPluginUpdate() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        BighelpQuietHours(enabled: true, startMinute: 22 * 60, endMinute: 7 * 60).save(fixture.defaults)
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let result = await fixture.service.applyQuietHours()
        #expect(result.needsPluginUpdate == [fixture.host.name])
        #expect(result.note == "Quiet hours needs a plugin update on \(fixture.host.name).")
        #expect(fixture.hostAPI.quietHoursPuts.isEmpty)
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.enabled == true,
                "Notifications stay on without Quiet Hours")
    }

    @Test func aComputerThatCanNotBeReachedIsNotCalledOutdated() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.hostAPI.quietHoursSupported = true
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        BighelpQuietHours(enabled: true, startMinute: 21 * 60, endMinute: 6 * 60).save(fixture.defaults)
        fixture.hostAPI.offline = true
        #expect(await fixture.service.applyQuietHours() == BighelpQuietHoursSyncResult())
        fixture.hostAPI.offline = false
        _ = await fixture.service.applyQuietHours()
        #expect(fixture.hostAPI.quietHoursPuts.last?["startMinute"] == .integer(21 * 60), "Sent once it's back")
    }

    @Test func anOlderPluginIsNeverAskedAboutPeerChats() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let client = try DirectHermesConversationClient(rpc: IdleRPC(), hostIdentity: fixture.host.principalIdentity,
            profile: "default", runtimeID: "runtime", storedID: "stored", title: "Fixture", epoch: "epoch",
            drafts: DirectHermesDraftStore(root: fixture.root.appending(path: "drafts")))
        let model = ChatModel(conversationID: client.conversationID, client: client, initialItems: [])
        client.model = model
        try await fixture.service.onChatOpened(host: fixture.host, chat: DirectHermesChat(id: client.conversationID, client: client, model: model))
        await fixture.service.applyAlertPreferences()
        #expect(fixture.hostAPI.peerChatPuts.isEmpty)
    }

    @Test func sealedAlertHostGetsThisPhonesKeyDirectlyAndOnce() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.hostAPI.sealedAlerts = true
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let key = try BighelpSealedAlertRecipient.key(store: fixture.sealedKeys)
        #expect(fixture.hostAPI.recipientKeys == [BighelpSealedAlertRecipient.publicKey(key)])
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.sealedRecipientKeyID
            == BighelpSealedAlert.keyID(key.publicKey.x963Representation))
        let grant = fixture.account.template
        let sender = try #require(try fixture.sealedSenders.sender(grantID: grant.grantId))
        #expect(sender.hostPublicKey == grant.hostPublicKey && sender.hostKeyID == grant.hostKeyId)

        // Opening a chat keeps the key the host already has.
        let client = try DirectHermesConversationClient(rpc: IdleRPC(), hostIdentity: fixture.host.principalIdentity,
            profile: "default", runtimeID: "runtime", storedID: "stored", title: "Fixture", epoch: "epoch",
            drafts: DirectHermesDraftStore(root: fixture.root.appending(path: "drafts")))
        let model = ChatModel(conversationID: client.conversationID, client: client, initialItems: [])
        client.model = model
        try await fixture.service.onChatOpened(host: fixture.host, chat: DirectHermesChat(id: client.conversationID, client: client, model: model))
        #expect(fixture.hostAPI.recipientKeys.count == 1)
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.subscriptions.contains("stored") == true)

        // Removing the host forgets which key may sign its alerts.
        try fixture.service.removeLocalEnrollment(host: fixture.host)
        #expect(try fixture.sealedSenders.sender(grantID: grant.grantId) == nil)
    }

    @Test func alertsForTheChatOnScreenAreRecognizedByTheirThread() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = try DirectHermesConversationClient(rpc: IdleRPC(), hostIdentity: "host", profile: "nova",
            runtimeID: "runtime", storedID: "20260927_010203_abcdef", title: "Chat", epoch: "epoch",
            drafts: DirectHermesDraftStore(root: root.appending(path: "drafts")))
        let model = ChatModel(conversationID: client.conversationID, client: client, initialItems: [])
        client.model = model
        let thread = ManagedNotificationValidation.sessionReference(profile: "nova", session: "20260927_010203_abcdef")
        let visible = BighelpVisibleChats.shared
        #expect(!visible.isShowing(thread: thread))
        visible.appeared(model)
        #expect(visible.isShowing(thread: thread))
        #expect(!visible.isShowing(thread: ManagedNotificationValidation.sessionReference(profile: "nova", session: "other")))
        #expect(!visible.isShowing(thread: ""))
        visible.disappeared(model)
        #expect(!visible.isShowing(thread: thread))
    }

    @Test func hostWithoutSealedAlertsNeverGetsAKey() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        #expect(fixture.hostAPI.recipientKeys.isEmpty)
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.sealedRecipientKeyID == nil)
        #expect(try fixture.sealedSenders.load().isEmpty)
    }

    @Test(arguments: [false, true])
    func independentChatSubscribesUsingItsNativeAuthorityOnlyAfterOptIn(dashboard: Bool) async throws {
        let fixture = try Fixture(independent: true, dashboard: dashboard)
        defer { fixture.cleanup() }
        try fixture.registry.credentialVault(for: fixture.host).save(fixture.connection)
        let authority = try dashboard
            ? WorkspaceAuthority.dashboard(endpointIdentity: fixture.connection.endpoint.identity)
            : WorkspaceAuthority.direct(endpointIdentity: fixture.connection.endpoint.identity,
                providerID: "basic", userID: "person")
        let owner = WorkspaceOwner(authority: authority, authenticationGeneration: UUID(), connectionGeneration: UUID())
        let coordinate = try WorkspaceSessionCoordinate(owner: owner, profileID: "default", sessionID: "native-chat",
            storedSessionID: "stored", runtimeSessionID: "runtime")
        let client = try DirectHermesConversationClient(rpc: IdleRPC(), hostIdentity: authority.cacheScopeID,
            profile: "default", runtimeID: "runtime", storedID: "stored", title: "Fixture", epoch: "epoch",
            drafts: DirectHermesDraftStore(root: fixture.root.appending(path: "drafts")), workspaceSession: coordinate)
        let model = ChatModel(conversationID: client.conversationID, client: client, initialItems: [])
        client.model = model
        let chat = DirectHermesChat(id: client.conversationID, client: client, model: model)
        #expect(fixture.service.ownsChat(host: fixture.host, client: client))
        #expect(fixture.account.requests.isEmpty)
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        let boundHost = try #require(fixture.registry.hosts.first)
        try await fixture.service.onChatOpened(host: boundHost, chat: chat)
        #expect(fixture.ledger.record(host: boundHost, profile: "default")?.subscriptions.contains("stored") == true)
        #expect(fixture.registry.connectionMode == .independent)
        #expect(fixture.registry.hosts.first?.accountID == nil)
    }

    @MainActor private final class IdleRPC: DirectHermesRPC {
        var onEvent: ((DirectHermesEvent) -> Void)?
        func request(_ method: String, params: [String: BighelpJSONValue]) async throws -> BighelpJSONValue {
            throw DirectHermesError.notConnected
        }
        func disconnect() async {}
    }

    @Test func lostCreateReceiptRecoversFromListWithoutSecondCreate() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.account.loseFirstCreate = true
        do { _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true }); Issue.record("Expected lost reply") }
        catch {}
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.creationBody != nil)
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        #expect(fixture.account.postBodies.count == 1)
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.enabled == true)
    }

    @Test func hostRemovalPersistsRevocationBeforeDeletingTrust() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = try await fixture.service.enroll(host: fixture.host, connection: fixture.connection, isCurrent: { true })
        try fixture.service.removeLocalEnrollment(host: fixture.host)
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.revokePending == true)
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.enabled == false)
        try await fixture.service.reconcilePendingRevocations()
        #expect(fixture.ledger.record(host: fixture.host, profile: "default")?.revokePending == false)
        #expect(fixture.account.grant?.state == "revoked")
    }

    @MainActor private final class Account: BighelpManagedNotificationAccountAPI {
        var eventTypesOverride: [String]?
        var grant: BighelpManagedGrant?
        var postBodies: [Data] = []
        var requests: [String] = []
        var loseFirstCreate = false
        let template: BighelpManagedGrant
        init(_ template: BighelpManagedGrant) { self.template = template }
        /// The notification service's phone routes for Live Activity rows, as the Worker answers them.
        var rowRegistrationRefusal: (status: Int, code: String)?
        /// Answers for the next DELETEs, first in first out, before the service looks at what it holds.
        var rowDeleteAnswers: [(status: Int, code: String)] = []
        private(set) var rowPuts = 0
        private(set) var rowDeletes: [String] = []
        private var heldRows: [String: (revision: Int, sessionReference: String)] = [:]
        private func rowRoute(path: String, method: String, body: Data?) throws -> BighelpJSONValue {
            let parts = path.split(separator: "/").map(String.init)
            let id = try #require(parts.last), grant = parts[parts.count - 3]
            let fields = try body.map { try JSONDecoder().decode(BighelpJSONValue.self, from: $0) }?.object ?? [:]
            func activity(revision: Int, reference: String, status: String) -> BighelpJSONValue {
                .object(["version": .integer(1), "activity": .object(["grantId": .string(grant), "activityId": .string(id),
                    "sessionReference": .string(reference), "revision": .integer(revision), "status": .string(status),
                    "leaseExpires": fields["leaseExpires"] ?? .integer(1_800_010_000)])])
            }
            if method == "PUT" {
                rowPuts += 1
                if let refusal = rowRegistrationRefusal {
                    throw BighelpLinkAPIError.requestFailed(status: refusal.status, code: refusal.code)
                }
                let revision = try #require(fields["revision"]?.integer), reference = try #require(fields["sessionReference"]?.string)
                heldRows[id] = (revision, reference)
                return activity(revision: revision, reference: reference, status: "active")
            }
            rowDeletes.append(id)
            if !rowDeleteAnswers.isEmpty {
                let answer = rowDeleteAnswers.removeFirst()
                throw BighelpLinkAPIError.requestFailed(status: answer.status, code: answer.code)
            }
            // A card the service never stored: 404 {version, error: {code, message}}.
            guard let held = heldRows[id] else {
                throw BighelpLinkAPIError.requestFailed(status: 404, code: "notification_activity_unknown")
            }
            let revision = try #require(fields["revision"]?.integer)
            guard revision == held.revision + 1 else {
                throw BighelpLinkAPIError.requestFailed(status: 409, code: "notification_activity_conflict")
            }
            heldRows[id] = (revision, held.sessionReference)
            return activity(revision: revision, reference: held.sessionReference, status: "revoked")
        }
        func managedNotificationRequest(path: String, method: String, body: Data?, credentials: BighelpManagedNotificationCredentials) async throws -> BighelpJSONValue {
            requests.append(path)
            if path.contains("/live-activities/") { return try rowRoute(path: path, method: method, body: body) }
            if path == BighelpManagedNotificationService.root + "/buzzkit/identity" {
                return .object(["version": .integer(2), "identity": .object([
                    "externalId": .string("notify_" + String(repeating: "a", count: 43)),
                    "identityHash": .string(String(repeating: "b", count: 64))])])
            }
            if path == BighelpManagedNotificationService.root + "/buzzkit/status" {
                return .object(["version": .integer(2), "readiness": .object([
                    "configured": .boolean(true),
                    "pushCredentials": .array([.object(["environment": .string("sandbox"), "status": .string("active")])]),
                    "subscriber": .object(["identified": .boolean(true), "verified": .boolean(true),
                        "activeIOSPushEnvironments": .array([.string("sandbox")]),
                        "currentDevice": .object(["matched": .boolean(true), "environment": .string("sandbox"),
                            "enabled": .boolean(true), "active": .boolean(true), "subscriptionId": .string("wake-subscription")])]),
                    "topicSlugs": .array(BighelpBuzzKitTopic.allCases.map { .string($0.rawValue) })])])
            }
            if method == "POST" {
                postBodies.append(try #require(body))
                let intent = try JSONDecoder().decode(BighelpManagedGrantIntent.self, from: #require(body))
                let id = intent.profile == template.profile ? template.grantId : UUID().uuidString.lowercased()
                grant = BighelpManagedGrant(grantId: id, instanceId: template.instanceId, hostKeyId: template.hostKeyId, hostPublicKey: template.hostPublicKey,
                    authorizationEpoch: template.authorizationEpoch, profile: intent.profile, eventTypes: eventTypesOverride ?? template.eventTypes,
                    createdAt: intent.expiresAt - 2_592_000, expiresAt: intent.expiresAt, revision: 1,
                    provider: "buzzkit", subscriberScope: template.subscriberScope, state: "active")
                if loseFirstCreate { loseFirstCreate = false; throw DirectHermesError.disconnected(outcomeUnknown: true) }
            }
            if method == "DELETE", let value = grant {
                grant = BighelpManagedGrant(grantId: value.grantId, instanceId: value.instanceId, hostKeyId: value.hostKeyId, hostPublicKey: value.hostPublicKey,
                    authorizationEpoch: value.authorizationEpoch, profile: value.profile,
                    eventTypes: value.eventTypes, createdAt: value.createdAt, expiresAt: value.expiresAt, revision: value.revision+1,
                    provider: "buzzkit", subscriberScope: "account", state: "revoked")
            }
            if method == "GET" { return .object(["version":.integer(1),"grants":.array(try [grant].compactMap{$0}.map(Self.value))]) }
            return .object(["version":.integer(1),"grant":try Self.value(#require(grant))])
        }
        static func value(_ grant: BighelpManagedGrant) throws -> BighelpJSONValue {
            try JSONDecoder().decode(BighelpJSONValue.self, from: JSONEncoder().encode(grant))
        }
    }
    @MainActor private final class Host: DirectHostNotificationServing {
        let account: Account; let trust: BighelpNotificationHostTrustStore
        var sawPinnedClaim = false
        var hasPersistedGrant: () -> Bool = { false }
        var producerLoaded = true
        var supportedEvents = ManagedNotificationValidation.eventTypes.sorted()
        var sealedAlerts = false
        var peerChatPreference = false
        var workflowPreference = false
        var workflowPuts: [[String: Bool]] = []
        var kindsPreference = false
        var kindPuts: [[String: Bool]] = []
        var peerChatPuts: [Bool] = []
        var scheduledLinksPreference = false
        var scheduledLinkPuts: [Bool] = []
        var channelsPreference = false
        var channelPuts: [BighelpChannelAlerts.Rules] = []
        var reportedChannels: [[String: String]] = []
        var channelListReads = 0
        var quietHoursSupported = false
        var quietHoursPuts: [[String: BighelpJSONValue]] = []
        var recipientKeys: [String] = []
        init(_ account: Account, _ trust: BighelpNotificationHostTrustStore) { self.account=account;self.trust=trust }
        var offline = false
        var holdWorkSnapshot = false
        var workContinuation: CheckedContinuation<Void, Never>?
        /// How many times the phone asked about a chat's work, and after how many the computer knows the turn.
        var workReads = 0
        var runningWorkAfterReads: Int?
        var enrollRejection: DirectHostNotificationError?
        var removedGrants: [String] = []
        /// The agent each client was made for (`?profile=`), in order.
        var profiles: [String?] = []
        /// Grants this computer no longer holds, answered as the plugin does once the service
        /// said a grant was unknown or changed. Claiming a grant again holds it again.
        var droppedGrants: Set<String> = []
        func request(_ suffix: String, method: String, body: [String: BighelpJSONValue]?, isCurrent: @escaping @MainActor () -> Bool) async throws -> BighelpJSONValue {
            guard isCurrent() else { throw DirectHermesError.secureStorageChanged }
            if offline { throw DirectHermesError.notConnected }
            if suffix.hasSuffix("/work"), method == "POST" {
                workReads += 1
                if holdWorkSnapshot { await withCheckedContinuation { workContinuation = $0 } }
                // Like the plugin: it knows a turn from the turn's first model request on, not before.
                if let after = runningWorkAfterReads, workReads > after,
                   let profile = body?["profile"]?.string, let session = body?["sessionId"]?.string {
                    return .object(["version": .integer(1), "grantId": .string(account.template.grantId), "work": .object([
                        "profile": .string(profile), "sessionId": .string(session), "turnId": .string("canonical-turn"),
                        "phase": .string("thinking"), "activeSubagentCount": .integer(0), "terminal": .boolean(false),
                        "outcome": .null, "observedAt": .integer(Int(Date().timeIntervalSince1970))])])
                }
                return .object(["version": .integer(1), "grantId": .string(account.template.grantId), "work": .null])
            }
            if method == "DELETE", suffix.hasPrefix("/enrollments/"), !suffix.dropFirst(13).contains("/") {
                // The plugin's remove(): deletes the grant's subscriptions, pending
                // alerts, Live Activities, recipient key and avatar keys.
                let grant = String(suffix.dropFirst(13))
                removedGrants.append(grant)
                return .object(["version": .integer(1), "state": .string("removed"), "grantId": .string(grant)])
            }
            if suffix == "/capabilities" { return .object(["version":.integer(1),"hostKeyId":.string(account.template.hostKeyId),
                "hostPublicKey":.string(account.template.hostPublicKey),"managedEnrollmentSupported":.boolean(true),
                "supportedEventTypes":.array(supportedEvents.map(BighelpJSONValue.string)),
                "richLiveActivitySupported":.boolean(true),
                "sealedAlerts":sealedAlerts ? .object(["version":.integer(2)]) : .null,
                "preferences":peerChatPreference ? .object(["peerChats":.boolean(true),
                                                            "workflows":.boolean(workflowPreference),
                                                            "scheduledLinks":.boolean(scheduledLinksPreference),
                                                            "channels":.boolean(channelsPreference),
                                                            "kinds":.boolean(kindsPreference)]) : .null,
                "producerCapabilities":.object(["sessionCompletion":.boolean(producerLoaded),"sessionFailure":.boolean(producerLoaded),"richLiveActivity":.boolean(producerLoaded),"nativeApproval":.boolean(supportedEvents.contains("approval.required")),"nativeClarification":.boolean(false)])]) }
            if suffix.hasSuffix("/preferences"), method == "PUT", let wanted = body?["peerChats"]?.boolean {
                peerChatPuts.append(wanted)
                var answer: [String: BighelpJSONValue] = ["version":.integer(1),"peerChats":.boolean(wanted)]
                // Like plugin 3.7.0: workflow switches are kept and sent back.
                if let workflows = body?["workflows"]?.object {
                    guard workflowPreference else { throw WorkspaceClientError.rejected(code: "invalid_request") }
                    workflowPuts.append(workflows.compactMapValues(\.boolean))
                    answer["workflows"] = .object(workflows)
                }
                // Like a plugin with scheduled links (#181): the choice is kept and sent back.
                if let links = body?["scheduledLinks"] {
                    guard scheduledLinksPreference, let wanted = links.boolean else {
                        throw WorkspaceClientError.rejected(code: "invalid_request")
                    }
                    scheduledLinkPuts.append(wanted)
                    answer["scheduledLinks"] = .boolean(wanted)
                }
                // Like plugin 3.49.0: the alert kinds are kept and sent back; an older plugin refuses them.
                if let kinds = body?["kinds"]?.object {
                    guard kindsPreference else { throw WorkspaceClientError.rejected(code: "invalid_request") }
                    kindPuts.append(kinds.compactMapValues(\.boolean))
                    answer["kinds"] = .object(kinds)
                }
                // Like plugin 3.27.0: channel rules are kept and sent back; an older plugin refuses them.
                if let channels = body?["channels"] {
                    guard channelsPreference, let rules = BighelpChannelAlerts.Rules(channels) else {
                        throw WorkspaceClientError.rejected(code: "invalid_request")
                    }
                    channelPuts.append(rules)
                    answer["channels"] = channels
                }
                return .object(answer)
            }
            if suffix.hasSuffix("/channels"), method == "GET" {
                guard channelsPreference else { throw WorkspaceClientError.rejected(code: "not_found") }
                channelListReads += 1
                return .object(["version": .integer(1), "profile": .string("default"),
                                "channels": .array(reportedChannels.map { .object($0.mapValues(BighelpJSONValue.string)) })])
            }
            if suffix.hasSuffix("/recipient-key"), method == "PUT", let key = body?["publicKey"]?.string {
                recipientKeys.append(key)
                let raw = try #require(BighelpNotificationBase64URL.decodeCanonical(key))
                return .object(["version":.integer(1),"recipientKeyId":.string(BighelpSealedAlert.keyID(raw))])
            }
            if suffix.hasSuffix("/sessions"), let body {
                let profile = try #require(body["profile"]?.string)
                let session = try #require(body["sessionId"]?.string)
                let grant = try #require(account.grant)
                guard grant.profile == profile, suffix == "/enrollments/\(grant.grantId)/sessions" else {
                    throw DirectHostNotificationError.rejected(status: 403, code: "notification_scope_forbidden")
                }
                return .object(["version":.integer(1),"grantId":.string(grant.grantId),
                    "profile":.string(profile),"sessionId":.string(session),"enabled":.boolean(true),
                    "sessionReference":.string(ManagedNotificationValidation.sessionReference(profile:profile,session:session))])
            }
            if method == "GET", suffix.hasPrefix("/enrollments/"), droppedGrants.contains(String(suffix.dropFirst(13))) {
                throw DirectHostNotificationError.rejected(status: 404, code: "notification_enrollment_inactive")
            }
            if suffix == "/enroll" {
                droppedGrants.removeAll()
                // The plugin's own refusal, as the real client reads `{"detail": {"code": …}}`.
                if let enrollRejection { throw enrollRejection }
                sawPinnedClaim = hasPersistedGrant()
            }
            return .object(["version":.integer(1),"grant":try Account.value(#require(account.grant))])
        }
        /// Like the plugin: only a context that lists the feature has the route.
        func nativeRequest(_ path: String, feature: String, body: [String: BighelpJSONValue],
                           isCurrent: @escaping @MainActor () -> Bool) async throws -> BighelpJSONValue {
            guard isCurrent() else { throw DirectHermesError.secureStorageChanged }
            if offline { throw DirectHermesError.notConnected }
            guard quietHoursSupported, feature == BighelpQuietHours.feature, path == BighelpQuietHours.route else {
                throw DirectHostNotificationError.featureUnavailable
            }
            quietHoursPuts.append(body)
            var window = body
            let grant = window.removeValue(forKey: "grantId") ?? .null
            return .object(["version": .integer(1), "grantId": grant, "quietHours": .object(window), "quietNow": .boolean(false)])
        }
    }
    @MainActor private final class Provider: BighelpManagedNotificationProvider {
        var retirements = 0
        var onRetirement: (@MainActor () async -> Void)?
        func retireIdentityForLocalErasure() async {
            retirements += 1
            await onRetirement?()
        }
        var registrations = 0
        var registrationRequirements: [Bool] = []
        var readinessError: (any Error)?
        var identifyErrors: [any Error] = []
        var identifiedDeviceIDs: [String] = []
        func identify(accountAPI: any BighelpManagedNotificationAccountAPI, credentials: BighelpManagedNotificationCredentials) async throws {
            identifiedDeviceIDs.append(credentials.deviceID)
            if !identifyErrors.isEmpty { throw identifyErrors.removeFirst() }
        }
        func registerCurrentDevice() async throws { registrations += 1 }
        func refreshProviderReadiness(accountAPI: any BighelpManagedNotificationAccountAPI,
                                      credentials: BighelpManagedNotificationCredentials,
                                      requiringCurrentRegistration: Bool) async throws -> BighelpBuzzKitProviderReadiness {
            registrationRequirements.append(requiringCurrentRegistration)
            return try await refreshProviderReadiness(accountAPI: accountAPI, credentials: credentials)
        }
        func refreshProviderReadiness(accountAPI: any BighelpManagedNotificationAccountAPI, credentials: BighelpManagedNotificationCredentials) async throws -> BighelpBuzzKitProviderReadiness {
            if let readinessError { throw readinessError }
            return .init(configured: true, pushCredentials: [.init(environment: "sandbox", status: "active", validatedAt: nil, lastError: nil)],
                  subscriber: .init(identified: true, verified: true, activeIOSPushEnvironments: ["sandbox"],
                    currentDevice: .init(matched: true, environment: "sandbox", enabled: true, active: true, subscriptionId: "fixture-subscription")),
                  topicSlugs: BighelpBuzzKitTopic.allCases.map(\.rawValue))
        }
    }
    @MainActor private final class WakeSDK: BighelpAwaitableBuzzKitSDK {
        var isConfigured = true
        var externalID = ""
        var identifications = 0
        var onRegister: (@MainActor () async throws -> Void)?
        func identify(_ externalId: String, identityHash: String) { externalID = externalId; identifications += 1 }
        func identifyAndWait(_ externalId: String, identityHash: String) async throws { identify(externalId, identityHash: identityHash) }
        func logout() {}
        func logoutAndWait() async throws {}
        func notificationPermission() async -> UNAuthorizationStatus { .authorized }
        func registerForPush() async throws { try await onRegister?() }
        func registerPushSubscription(deviceToken: Data) async throws -> BuzzKit.PushSubscriptionRegistration {
            .init(id: "wake-subscription", externalId: externalID,
                endpoint: deviceToken.map { String(format: "%02x", $0) }.joined(), environment: .sandbox)
        }
        func migrateLegacyPreferences() async throws {}
        func observeActivities() {}
    }

    @MainActor private final class MemoryIdentityVault: BighelpNotificationIdentityVault {
        var value: BighelpNotificationIdentityLoad = .none
        private(set) var loads = 0
        func load() throws -> BighelpNotificationIdentityLoad { loads += 1; return value }
        func save(_ record: BighelpNotificationIdentityRecord) throws { value = .current(record) }
        func delete() throws { value = .none }
    }
    @MainActor private final class NoNetworkTransport: BighelpLinkHTTPTransport {
        private(set) var bindingRequests = 0
        var installationRevokeFails = false
        private(set) var revokedInstallations: [String] = []
        /// The phone can't reach the notification service: URLSession's own error.
        var bootstrapError: URLError?
        /// The Worker turns the sign-up down with one of its codes.
        var bootstrapRefusal: (status: Int, code: String)?
        private(set) var bootstrapAttempts = 0

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            if request.url?.path == BighelpNotificationBrokerClient.bootstrapPath {
                bootstrapAttempts += 1
                if let bootstrapError { throw bootstrapError }
                if let bootstrapRefusal, let url = request.url,
                   let response = HTTPURLResponse(url: url, statusCode: bootstrapRefusal.status, httpVersion: nil, headerFields: nil) {
                    let body = try JSONSerialization.data(withJSONObject: [
                        "version": 2, "error": ["code": bootstrapRefusal.code],
                    ])
                    return (body, response)
                }
            }
            if request.httpMethod == "POST",
               request.url?.path == BighelpNotificationBrokerClient.bootstrapPath,
               let requestBody = request.httpBody,
               let object = try JSONSerialization.jsonObject(with: requestBody) as? [String: Any],
               let installationID = object["installationId"] as? String,
               let url = request.url,
               let response = HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil) {
                let body = try JSONSerialization.data(withJSONObject: [
                    "version": 2,
                    "credential": [
                        "scope": "notification-only",
                        "installationId": installationID,
                        "authorizationEpoch": 1,
                    ],
                ])
                return (body, response)
            }
            if request.httpMethod == "POST",
               request.url?.path == "/v1/notifications/installations/current/account-binding",
               request.value(forHTTPHeaderField: "x-loopdy-notification-installation") != nil,
               request.value(forHTTPHeaderField: "x-loopdy-account-device-id") == "fixture-mobile",
               let requestBody = request.httpBody,
               let object = try JSONSerialization.jsonObject(with: requestBody) as? [String: Any],
               object["version"] as? Int == 1,
               let grantID = object["grantId"] as? String,
               let url = request.url,
               let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) {
                bindingRequests += 1
                let body = try JSONSerialization.data(withJSONObject: [
                    "version": 2,
                    "binding": ["installationId": request.value(
                        forHTTPHeaderField: "x-loopdy-notification-installation"
                    )!, "grantId": grantID, "state": "active"],
                ])
                return (body, response)
            }
            if request.httpMethod == "DELETE",
               request.url?.path == BighelpNotificationBrokerClient.currentInstallationPath,
               installationRevokeFails, let url = request.url,
               let response = HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil) {
                // The Worker when BuzzKit doesn't confirm deleting the subscriber.
                let body = try JSONSerialization.data(withJSONObject: [
                    "version": 2, "error": ["code": "notification_cleanup_unavailable"],
                ])
                return (body, response)
            }
            if request.httpMethod == "DELETE",
               request.url?.path == BighelpNotificationBrokerClient.currentInstallationPath,
               let installationID = request.value(forHTTPHeaderField: "x-loopdy-notification-installation"),
               let url = request.url,
               let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) {
                revokedInstallations.append(installationID)
                let body = try JSONSerialization.data(withJSONObject: [
                    "version": 2,
                    "installation": ["installationId": installationID, "state": "revoked"],
                ])
                return (body, response)
            }
            Issue.record("Unexpected network request in isolated notification fixture")
            throw DirectHermesError.invalidResponse
        }
    }
    @MainActor private final class Fixture {
        let root: URL; let registry: BighelpHostRegistry; private let storedHost: BighelpConfiguredHost
        var host: BighelpConfiguredHost { registry.hosts.first { $0.id == storedHost.id } ?? storedHost }
        let connection: DirectHermesSavedConnection; let ledger: BighelpManagedNotificationLedger
        let trust: BighelpNotificationHostTrustStore; let service: BighelpManagedNotificationService
        let sealedKeys = BighelpNotificationRecipientKeyStore(accessGroup: nil, account: "test." + UUID().uuidString)
        let sealedSenders = BighelpSealedAlertSenderStore(accessGroup: nil, service: "app.loopdy.test.sealed." + UUID().uuidString)
        let account: Account; let hostAPI: Host
        private let notificationTransport: NoNetworkTransport
        var bindingRequests: Int { notificationTransport.bindingRequests }
        var transport: NoNetworkTransport { notificationTransport }
        let defaultsSuite: String
        let defaults: UserDefaults
        let identityVault = MemoryIdentityVault()
        let provider = Provider()
        init(approvalSupported: Bool = false, independent: Bool = false, dashboard: Bool = false,
             permissionGranted: Bool = true, notificationDeviceID: String? = nil,
             providerOverride: (any BighelpManagedNotificationProvider)? = nil, enrollmentProfiles: [String] = [],
             refreshProfiles: @escaping @MainActor () async throws -> Void = {},
             readProfiles: (@MainActor () -> [String])? = nil) throws {
            root=FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
            let suite = "bighelp.test.notifications." + UUID().uuidString
            defaultsSuite = suite
            defaults = UserDefaults(suiteName: suite)!
            let deviceID = "fixture-mobile"
            registry=BighelpHostRegistry(root:root.appending(path:"hosts"),keychainService:"app.loopdy.test."+UUID().uuidString)
            registry.bind(deviceID:deviceID,authorizationEpoch:1)
            if independent { registry.useIndependentWorkspace() }
            let endpoint=try DirectHermesEndpoint(address:"https://host.example")
            connection = dashboard
                ? DirectHermesSavedConnection(endpoint: endpoint, authentication: .dashboardSession(token: "fixture-session", automatic: true))
                : DirectHermesSavedConnection(endpoint:endpoint,authentication:.bearer(accessToken:UUID().uuidString,refreshToken:nil,expiresAt:nil),provider:"basic",userID:"person")
            let host=BighelpConfiguredHost(id:UUID(),accountScope:try #require(registry.accountScope),accountID:independent ? nil : deviceID,endpoint:endpoint,principalIdentity:connection.identity,name:"Host", connectionMode: independent ? .independent : nil)
            storedHost = host
            struct Snapshot: Encodable { let version:Int; let hosts:[BighelpConfiguredHost];let selected:UUID? }
            let hostRoot = root.appending(path: independent ? "hosts-independent" : "hosts")
            try FileManager.default.createDirectory(at:hostRoot,withIntermediateDirectories:true)
            try JSONEncoder().encode(Snapshot(version: independent ? 2 : 1,hosts:[host],selected:host.id)).write(to:hostRoot.appending(path:host.accountScope+".json"))
            registry.retryLoading()
            registry.workspace(for:host).selectedProfile="default"
            let hostKey=P256.Signing.PrivateKey().publicKey.x963Representation
            let hostKeyID=BighelpNotificationBase64URL.encode(Data(SHA256.hash(data:hostKey)))
            let template=BighelpManagedGrant(grantId:UUID().uuidString.lowercased(),instanceId:host.hostConnectionID.lowercased(),hostKeyId:hostKeyID,hostPublicKey:BighelpNotificationBase64URL.encode(hostKey),
                authorizationEpoch:1,profile:"default",eventTypes:ManagedNotificationValidation.eventTypes.sorted(),
                createdAt:1_800_000_000,expiresAt:1_800_010_000,revision:1,provider:"buzzkit",subscriberScope:"notification-instance",state:"active")
            account=Account(template)
            trust=BighelpNotificationHostTrustStore(accessGroup:nil,service:"app.loopdy.test.trust."+UUID().uuidString)
            let hostClient=Host(account,trust)
            // All four notification categories are required by the current enrollment contract.
            hostAPI=hostClient
            ledger=try BighelpManagedNotificationLedger(root:root.appending(path:"ledger"))
            let localLedger = ledger
            let localHostID = host.id
            let localRegistry = registry
            hostClient.hasPersistedGrant = {
                guard let current = localRegistry.hosts.first(where: { $0.id == localHostID }) else { return false }
                return localLedger.record(host: current, profile: "default")?.grant != nil
            }
            let noNetwork = NoNetworkTransport()
            notificationTransport = noNetwork
            let broker = BighelpNotificationBrokerClient(transport: noNetwork)
            identityVault.value = .current(.active(.init(
                deviceID: notificationDeviceID ?? deviceID,
                authorizationEpoch: 1,
                signingPrivateKey: P256.Signing.PrivateKey()
            )))
            let identity = BighelpNotificationIdentityCoordinator(vault: identityVault, broker: broker)
            service=BighelpManagedNotificationService(identity:identity,api:account,requestPermission:{permissionGranted},registry:registry,ledger:ledger,
                activityKeys:BighelpManagedActivityKeychain(service:"app.loopdy.test.activities."+UUID().uuidString),hostClient:{_, profile in hostClient.profiles.append(profile); return hostClient},now:{Date(timeIntervalSince1970:1_800_000_100)},buzzKit:providerOverride ?? provider,
                sealedRecipientKeys:sealedKeys,sealedSenders:sealedSenders,defaults:defaults,
                refreshEnrollmentProfiles: { _ in try await refreshProfiles() },
                enrollmentProfiles: { _ in readProfiles?() ?? enrollmentProfiles })
        }
        /// A Live Activity's owner as the registrar saves it when the activity starts.
        @discardableResult
        func saveActivityOwner(storedSessionID: String, hostConnectionID: String? = nil,
                               retired: Bool = false, nativeID: String? = nil,
                               canonicalTurnID: String? = nil) throws -> BighelpManagedActivityOwner {
            let grant = try #require(ledger.record(host: host, profile: "default")?.grant)
            let hostConnection = hostConnectionID ?? host.hostConnectionID
            let nativeID = nativeID ?? UUID().uuidString
            let owner = BighelpManagedActivityOwner(accountScope: host.notificationScope,
                accountID: try host.notificationAccountID(), hostConnectionID: hostConnection,
                grantID: grant.grantId, profile: "default", storedSessionID: storedSessionID,
                opaqueSessionID: "native-" + ManagedNotificationValidation.digest(
                    [host.notificationScope, hostConnection, "default", storedSessionID].joined(separator: "\0")),
                nativeActivityID: nativeID, relayActivityID: BighelpManagedActivityDriver.relayID(nativeID),
                canonicalTurnID: canonicalTurnID, localTurnID: "turn", firstObservedAt: 1_800_000_100,
                remoteOwned: false, retired: retired)
            try ledger.save(owner)
            return owner
        }
        /// A row of the shared card, as the group driver names it.
        static func rowID() -> String { "\(UUID().uuidString)|row|\(Int(Date().timeIntervalSince1970 * 1_000_000))-\(UUID().uuidString.lowercased())" }
        /// What the registrar saves once a card's end could not reach the service.
        func savePendingRevocation(for owner: BighelpManagedActivityOwner) throws {
            let revoke = try ManagedNotificationValidation.data(BighelpJSONValue.object([
                "version": .integer(2), "revision": .integer(2), "timestamp": .integer(1_800_000_100)]))
            try service.activityKeys.save(BighelpManagedActivityRequest(owner: owner, registrationBody: Data("{}".utf8),
                coordinatorReference: "reference", pushToken: "abcd", revision: 1, timestamp: 1_800_000_000,
                leaseExpires: 1_800_000_900, pendingRevocationBody: revoke, registrationConfirmed: true))
        }
        func cleanup(){ defaults.removePersistentDomain(forName: defaultsSuite); try? trust.removeAll(); try? sealedKeys.remove(); try? sealedSenders.removeAll(); registry.bind(deviceID:nil,authorizationEpoch:nil); try? FileManager.default.removeItem(at:root) }
    }
}
