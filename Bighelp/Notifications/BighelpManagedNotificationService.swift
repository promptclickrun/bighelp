import Foundation
import os

struct BighelpManagedNotificationSetupError: Error, LocalizedError, Equatable, Sendable {
    enum Stage: String, Equatable, Sendable {
        case providerBootstrap
        case providerIdentity
        case notificationPermission
        case deviceRegistration
        case providerReadiness
    }

    let stage: Stage
    let code: String?
    /// The error underneath, in privacy-safe words, so a network or service failure inside the
    /// push service's steps gets the code that names it (NS-101, NS-118).
    let underlying: BighelpNotificationErrorKind?

    init(stage: Stage, code: String? = nil, underlying: BighelpNotificationErrorKind? = nil) {
        self.stage = stage
        self.code = code
        self.underlying = underlying
    }

    /// The diagnostic code is appended when present so a failing stage names
    /// its failure mode in user-visible messages and logs.
    var errorDescription: String? {
        let base: String = switch stage {
        case .providerBootstrap:
            "Notification setup is unavailable. Update Bighelp and try again."
        case .providerIdentity:
            "Notification setup failed. Try again."
        case .notificationPermission:
            "Allow notifications for Bighelp in Settings, then try again."
        case .deviceRegistration:
            "Bighelp could not register this device for notifications. Check notification access and try again."
        case .providerReadiness:
            "The notification provider has not confirmed this device yet. Try again."
        }
        if let code { return "\(base) (code: \(code))" }
        return base
    }
}

/// Where Turn off notifications is, for its progress line.
enum BighelpNotificationTurnOffStep: Equatable, Sendable {
    case hosts, service, device
}

struct BighelpNotificationTurnOffResult: Equatable, Sendable {
    /// Hosts that couldn't delete their copy yet. They can no longer send
    /// notifications, and bighelp asks them again later.
    let unreachableHosts: [String]
    /// This device's saved identity couldn't be read, so the notification service wasn't asked to
    /// cancel it; only this device's copy was deleted.
    var registrationLeftOnService = false
}

@MainActor
protocol BighelpManagedNotificationProvider: AnyObject {
    func identify(accountAPI: any BighelpManagedNotificationAccountAPI, credentials: BighelpManagedNotificationCredentials) async throws
    func registerCurrentDevice() async throws
    func refreshProviderReadiness(
        accountAPI: any BighelpManagedNotificationAccountAPI,
        credentials: BighelpManagedNotificationCredentials,
        requiringCurrentRegistration: Bool
    ) async throws -> BighelpBuzzKitProviderReadiness
    func retireIdentityForLocalErasure() async
}
extension BighelpBuzzKitRuntime: BighelpManagedNotificationProvider {}

@MainActor
final class BighelpManagedNotificationService: HostNotificationSetupServing {
    /// A client for one agent's notification routes on a computer: each agent keeps its own journal there.
    /// Without a profile, requests reach the agent the dashboard runs as.
    typealias HostClientFactory = @MainActor (BighelpConfiguredHost, _ profile: String?) throws -> any DirectHostNotificationServing
    private let buzzKit: any BighelpManagedNotificationProvider
    private let identity: BighelpNotificationIdentityCoordinator
    private let api: any BighelpManagedNotificationAccountAPI
    private let requestPermission: @MainActor () async throws -> Bool
    let registry: BighelpHostRegistry
    let ledger: BighelpManagedNotificationLedger
    let activityKeys: BighelpManagedActivityKeychain

    private let hostClient: HostClientFactory
    private let refreshEnrollmentProfiles: @MainActor (BighelpConfiguredHost) async throws -> Void
    private let enrollmentProfiles: @MainActor (BighelpConfiguredHost) -> [String]
    private let now: () -> Date
    private let sealedRecipientKeys: BighelpNotificationRecipientKeyStore
    private let sealedSenders: BighelpSealedAlertSenderStore
    private let defaults: UserDefaults
    private var enrolling = Set<String>()
    /// Computers whose setup is being checked or repaired now, and when each was last checked.
    private var repairing = Set<String>()
    private var repairChecks: [String: Date] = [:]
    private var revocationInFlight = false
    private var opening: UUID?
    private var retiredHosts = Set<String>()
    var activityRuntime: BighelpManagedNativeActivityRuntime?
    /// Gives the notification service this device's push address, so it can send straight to Apple.
    /// Set by the app's composition; absent in tests that don't cover it.
    var pushRegistrar: BighelpPushRegistrar?

    /// Main's exact admitted projection seam. A raw event callback after model
    /// application is not enough to reconstruct parent final/turn ownership.
    var nativeEventObserver: (@MainActor (BighelpConfiguredHost, DirectHermesEvent) async -> Void)?

    init(identity: BighelpNotificationIdentityCoordinator, api: any BighelpManagedNotificationAccountAPI,
         requestPermission: @escaping @MainActor () async throws -> Bool,
         registry: BighelpHostRegistry, ledger: BighelpManagedNotificationLedger,
         activityKeys: BighelpManagedActivityKeychain = BighelpManagedActivityKeychain(),
         hostClient: @escaping HostClientFactory, now: @escaping () -> Date = Date.init,
         buzzKit: any BighelpManagedNotificationProvider = BighelpBuzzKitRuntime.shared,
         sealedRecipientKeys: BighelpNotificationRecipientKeyStore = BighelpSealedAlertRecipient.store,
         sealedSenders: BighelpSealedAlertSenderStore = BighelpSealedAlertSenderStore(),
         defaults: UserDefaults = .standard,
         refreshEnrollmentProfiles: (@MainActor (BighelpConfiguredHost) async throws -> Void)? = nil,
         enrollmentProfiles: (@MainActor (BighelpConfiguredHost) -> [String])? = nil) {
        self.refreshEnrollmentProfiles = refreshEnrollmentProfiles ?? { try await registry.workspace(for: $0).refreshEnrollmentProfiles() }
        self.enrollmentProfiles = enrollmentProfiles ?? { registry.workspace(for: $0).profiles.map(\.id) }
        self.buzzKit = buzzKit
        self.defaults = defaults
        self.sealedRecipientKeys = sealedRecipientKeys; self.sealedSenders = sealedSenders
        self.identity = identity; self.api = api
        self.requestPermission = requestPermission
        self.registry = registry; self.ledger = ledger; self.activityKeys = activityKeys
        self.hostClient = hostClient; self.now = now
    }

    func enroll(host: BighelpConfiguredHost, connection: DirectHermesSavedConnection,
                isCurrent: @escaping @MainActor () -> Bool) async throws -> HostNotificationSetupResult {
        let workspace = registry.workspace(for: host)
        let selected = workspace.selectedProfile, generation = workspace.connectionGeneration
        let stillCurrent: @MainActor () -> Bool = {
            isCurrent() && workspace.connectionGeneration == generation && workspace.selectedProfile == selected
        }
        guard stillCurrent() else { throw DirectHermesError.secureStorageChanged }
        try await refreshEnrollmentProfiles(host)
        guard stillCurrent() else { throw DirectHermesError.secureStorageChanged }
        var listed = Set(enrollmentProfiles(host)).subtracting([selected])
        let result = try await enroll(host: host, connection: connection, agent: nil, isCurrent: stillCurrent)
        guard result == .enabled else { return result }
        guard let bound = registry.hosts.first(where: { $0.id == host.id && $0.principalIdentity == host.principalIdentity }),
              let primary = ledger.record(host: bound, profile: selected)?.grant else {
            throw DirectHermesError.secureStorageChanged
        }
        @MainActor func enrollSecondary(_ profile: String) async throws -> HostNotificationSetupResult {
            guard ManagedNotificationValidation.profile(profile) else { throw DirectHermesError.invalidResponse }
            // Recheck the same opt-in across every await. A reset, removal, profile switch or
            // sign-out while another agent is enrolling must not authorize the rest of the list.
            @MainActor func current() -> Bool {
                guard stillCurrent(), !turnOffPending, (try? credentials(for: bound)) != nil,
                      registry.workspace(for: bound).selectedProfile == selected,
                      enrollmentProfiles(bound).contains(profile),
                      let owner = ledger.record(host: bound, profile: selected), owner.enabled, !owner.revokePending,
                      owner.grant == primary, primary.state == "active", primary.expiresAt > timestamp else { return false }
                return true
            }
            guard current(), ledger.record(host: bound, profile: profile)?.revokePending != true else {
                throw DirectHermesError.secureStorageChanged
            }
            let next = try await enroll(host: bound, connection: connection, agent: profile, isCurrent: current)
            guard current() else { throw DirectHermesError.secureStorageChanged }
            return next
        }
        var completed = Set<String>(), newGrantIDs: [String: String] = [:]
        // A new agent may appear while grants are being registered. Bound retries if the host keeps changing.
        for _ in 0..<3 {
            for profile in listed.subtracting(completed).sorted() {
                let previous = ledger.record(host: bound, profile: profile)?.grant?.grantId
                let next = try await enrollSecondary(profile)
                guard next == .enabled else { return next }
                if let id = ledger.record(host: bound, profile: profile)?.grant?.grantId, id != previous { newGrantIDs[profile] = id }
                completed.insert(profile)
            }
            try await refreshEnrollmentProfiles(bound)
            guard stillCurrent(), !turnOffPending, let owner = ledger.record(host: bound, profile: selected),
                  owner.enabled, !owner.revokePending, owner.grant == primary else { throw DirectHermesError.secureStorageChanged }
            listed = Set(enrollmentProfiles(bound)).subtracting([selected])
            let removed = completed.subtracting(listed)
            if !removed.isEmpty {
                // Only roll back grants created by this run, never a pre-existing or replacement grant.
                for profile in removed {
                    guard let id = newGrantIDs[profile], var record = ledger.record(host: bound, profile: profile),
                          record.grant?.grantId == id else { continue }
                    record.enabled = false; record.revokePending = true
                    try ledger.save(record)
                }
                try await reconcilePendingRevocations()
                throw DirectHermesError.secureStorageChanged
            }
            if listed == completed { return .enabled }
        }
        throw DirectHermesError.secureStorageChanged
    }

    /// Sets up notifications for one agent on `host`: the agent in use, or `agent` when the phone
    /// sets up another agent of a computer it already has notifications for (`onChatOpened`).
    func enroll(host: BighelpConfiguredHost, connection: DirectHermesSavedConnection, agent: String?,
                isCurrent: @escaping @MainActor () -> Bool) async throws -> HostNotificationSetupResult {
        var host = host
        // Turning notifications on again replaces an unfinished turn-off.
        guard isCurrent() else { throw DirectHermesError.secureStorageChanged }
        if agent == nil { defaults.removeObject(forKey: Self.turnOffPendingKey) }
        guard !turnOffPending else { throw DirectHermesError.secureStorageChanged }
        var credentials = try await during(.serviceSignUp) { try await identity.resolveForEnrollment() }
        guard isCurrent(), registry.accountScope == host.accountScope,
              let current = registry.hosts.first(where: { $0.id == host.id }),
              current.principalIdentity == host.principalIdentity else {
            registry.notificationSetupError = "The selected Hermes instance changed while notification identity was being prepared."
            throw BighelpNotificationSetupFailure(.interrupted, step: .serviceSignUp, kind: .check("computer_changed"),
                                                  state: .prerequisitesRequired)
        }
        host = current
        func persistBinding() throws {
            let binding = BighelpHostNotificationBinding(
                deviceID: credentials.deviceID,
                authorizationEpoch: credentials.authorizationEpoch
            )
            if host.notificationBinding != nil && host.notificationBinding != binding {
                try removeLocalEnrollment(host: host)
            }
            host.notificationBinding = binding
            try registry.update(host)
        }
        try at(.savingSetup) { try persistBinding() }
        retiredHosts.remove(host.notificationScope + ":" + host.hostConnectionID)
        try at(.contextCheck) { try requireCurrent(host, credentials: credentials) }
        try at(.savingSetup) { try ledger.pruneExpiredRevocations(accountScope: host.notificationScope, now: timestamp) }
        let profile = agent ?? registry.workspace(for: host).selectedProfile
        guard ManagedNotificationValidation.profile(profile), connection.endpoint == host.endpoint,
              host.owns(connection) else {
            throw Self.named(.computerSignInChanged, .contextCheck, "connection_changed", was: DirectHermesError.identityChanged)
        }
        let key = BighelpManagedNotificationLedger.key(scope: host.notificationScope, host: host.hostConnectionID, profile: profile)
        guard enrolling.insert(key).inserted else {
            throw Self.named(.alreadyRunning, .contextCheck, "setup_running", was: DirectHermesError.tooManyRequests)
        }
        defer { enrolling.remove(key) }
        /// Setup's computer, agent and sign-in are still the ones it started with.
        @MainActor func check() throws {
            do {
                try requireCurrent(host, credentials: credentials)
                guard isCurrent(), agent != nil || registry.workspace(for: host).selectedProfile == profile else {
                    throw DirectHermesError.secureStorageChanged
                }
            } catch {
                throw BighelpNotificationSetupFailure(step: .contextCheck, error: error)
            }
        }
        try check()
        try await during(.pushSignIn) {
            do {
                try await buzzKit.identify(accountAPI: api, credentials: credentials)
            } catch let error as BighelpManagedNotificationSetupError
                where agent == nil && error.stage == .providerIdentity && error.code == "notification_credentials_revoked" {
                credentials = try await during(.serviceSignUp) {
                    try await identity.replaceRevokedForEnrollment(expected: credentials)
                }
                try at(.savingSetup) { try persistBinding() }
                retiredHosts.remove(host.notificationScope + ":" + host.hostConnectionID)
                try at(.contextCheck) { try requireCurrent(host, credentials: credentials) }
                try await buzzKit.identify(accountAPI: api, credentials: credentials)
            }
        }
        try check()
        // This is called only by the explicit setup Enable action, never startup.
        let permissionGranted = try await during(.permission) {
            try await providerOperation(stage: .notificationPermission) {
                try await requestPermission()
            }
        }
        try check()
        guard permissionGranted else {
            throw BighelpNotificationSetupFailure(step: .permission, error: BighelpManagedNotificationSetupError(
                stage: .notificationPermission, code: "notification_permission_required"))
        }
        try check()
        try await during(.pushRegistration) {
            try await providerOperation(stage: .deviceRegistration) {
                try await buzzKit.registerCurrentDevice()
            }
        }
        try check()
        // Explicit enablement requires both this attempt's current registration
        // and provider status readback for that exact subscription before any
        // host grant can be created or claimed.
        _ = try await during(.pushCheck) {
            try await providerOperation(stage: .providerReadiness) {
                try await buzzKit.refreshProviderReadiness(
                    accountAPI: api,
                    credentials: credentials,
                    requiringCurrentRegistration: true
                )
            }
        }
        try check()
        // Alongside BuzzKit's registration, on its own task: it never stops or delays setup.
        if let registrar = pushRegistrar { Task { await registrar.enrollmentFinished() } }
        let client = try at(.computerCheck) { try hostClient(host, profile) }
        let loaded: BighelpManagedCapabilities? = try await during(.computerCheck) {
            do {
                return try ManagedNotificationValidation.decode(BighelpManagedCapabilities.self,
                    from: await client.request("/capabilities", method: "GET", body: nil, isCurrent: { (try? check()) != nil }))
            } catch DirectHostNotificationError.backendRestartRequired {
                return nil
            }
        }
        guard let capabilities = loaded else { try check(); return .backendRestartRequired }
        try check(); try at(.computerCheck) { try capabilities.validate() }
        guard capabilities.managedEnrollmentSupported, capabilities.supportsCompletionEnrollment else { return .prerequisitesRequired }
        var record = ledger.record(host: host, profile: profile) ?? BighelpManagedEnrollmentRecord(
            accountScope: host.notificationScope, accountID: credentials.deviceID, hostConnectionID: host.hostConnectionID,
            profile: profile, creationBody: nil, enrollmentID: UUID().uuidString.lowercased(), grant: nil,
            richLiveActivitySupported: (capabilities.richLiveActivitySupported ?? capabilities.producerCapabilities.richLiveActivity),
            enabled: false, revokePending: false, subscriptions: [])
        if record.revokePending {
            try await during(.serviceGrant) {
                do { try await reconcilePendingRevocations() } catch DirectHermesError.tooManyRequests {
                    throw Self.named(.earlierRemovalPending, .serviceGrant, "removal_running", was: DirectHermesError.tooManyRequests)
                }
            }
            try check()
            guard let recovered = ledger.record(host: host, profile: profile), !recovered.revokePending else {
                throw Self.named(.earlierRemovalPending, .serviceGrant, "removal_pending", was: DirectHermesError.secureStorageChanged)
            }
            record = recovered
        }
        if let pin = record.grant {
            guard pin.hostPublicKey == capabilities.hostPublicKey, pin.hostKeyId == capabilities.hostKeyId else {
                throw Self.named(.computerKeyChanged, .serviceGrant, "computer_key_changed", was: DirectHermesError.identityChanged)
            }
        }
        var listed = try await during(.serviceGrant) { try await list(credentials) }
        try check()
        for stale in listed where stale.hostPublicKey == capabilities.hostPublicKey
            && stale.hostKeyId == capabilities.hostKeyId && stale.profile == profile
            && stale.state != "revoked" && stale.expiresAt <= timestamp {
            record.grant = stale; record.enabled = false; record.revokePending = true
            try at(.savingSetup) { try ledger.save(record) }
            listed = try await removeOldGrant(stale, credentials: credentials, check: check)
            record.grant = nil; record.creationBody = nil; record.revokePending = false
            record.subscriptions = []; record.enrollmentID = UUID().uuidString.lowercased()
            try at(.savingSetup) { try ledger.save(record) }
        }
        if let old = record.grant, listed.contains(where: { $0.grantId == old.grantId && $0.state == "revoked" }) {
            record.grant = nil; record.creationBody = nil; record.subscriptions = []; record.enabled = false
            record.enrollmentID = UUID().uuidString.lowercased(); try at(.savingSetup) { try ledger.save(record) }
        }
        // An earlier release could persist enabled metadata for the legacy topic
        // layout. Explicit opt-in authorizes replacing that grant; loading saved
        // metadata or opening Settings never widens an existing authority.
        let expectedEvents = capabilities.enrollmentEventTypes
        let obsolete = listed.filter {
            $0.hostPublicKey == capabilities.hostPublicKey && $0.hostKeyId == capabilities.hostKeyId
                && $0.profile == profile && $0.authorizationEpoch == credentials.authorizationEpoch
                && $0.state != "revoked" && $0.expiresAt > timestamp
                && ($0.instanceId != host.hostConnectionID.lowercased() || Set($0.eventTypes) != expectedEvents)
        }
        guard obsolete.count <= 1 else { throw Self.named(.manyOldGrants, .serviceGrant, "several_old_grants") }
        if let stale = obsolete.first {
            record.grant = stale; record.enabled = false; record.revokePending = true
            try at(.savingSetup) { try ledger.save(record) }
            listed = try await removeOldGrant(stale, credentials: credentials, check: check)
            record.grant = nil; record.creationBody = nil; record.revokePending = false
            record.subscriptions = []; record.enrollmentID = UUID().uuidString.lowercased()
            try at(.savingSetup) { try ledger.save(record) }
        }
        let matches = listed.filter { $0.hostPublicKey == capabilities.hostPublicKey && $0.hostKeyId == capabilities.hostKeyId
            && $0.profile == profile && $0.authorizationEpoch == credentials.authorizationEpoch
            && $0.state != "revoked" && $0.expiresAt > timestamp
            && $0.instanceId == host.hostConnectionID.lowercased()
            && ManagedNotificationValidation.validEnrollmentEventTypes($0.eventTypes) }
        guard matches.count <= 1 else { throw Self.named(.manyMatchingGrants, .serviceGrant, "several_matching_grants") }
        var grant: BighelpManagedGrant
        if let existing = matches.first {
            if let pinned = record.grant, pinned.expiresAt > timestamp, pinned.grantId != existing.grantId {
                throw Self.named(.grantDiffersFromSaved, .serviceGrant, "saved_grant_id_differs", was: DirectHermesError.identityChanged)
            }
            if let pinned = record.grant, !pinned.sameAuthority(as: existing) {
                throw Self.named(.grantDiffersFromSaved, .serviceGrant, "saved_grant_authority_differs",
                                 was: DirectHermesError.identityChanged)
            }
            if let frozen = record.creationBody {
                let intent = try Self.savedIntent(frozen)
                guard Set(intent.eventTypes) == Set(existing.eventTypes), intent.expiresAt == existing.expiresAt else {
                    throw Self.named(.grantDiffersFromSaved, .serviceGrant, "saved_request_differs",
                                     was: DirectHermesError.identityChanged)
                }
            }
            grant = existing
        } else {
            if record.creationBody == nil {
                let intent = BighelpManagedGrantIntent(version: 3, idempotencyKey: UUID().uuidString.lowercased(),
                    instanceId: host.hostConnectionID.lowercased(),
                    hostPublicKey: capabilities.hostPublicKey, hostKeyId: capabilities.hostKeyId, profile: profile,
                    eventTypes: capabilities.enrollmentEventTypes.sorted(),
                    expiresAt: timestamp + 2_592_000)
                record.creationBody = try at(.serviceGrant) { try ManagedNotificationValidation.data(intent) }
                try check(); try at(.savingSetup) { try ledger.save(record) } // durable BEFORE cloud mutation
            }
            guard let body = record.creationBody else {
                throw Self.named(.savedGrantRequestDamaged, .serviceGrant, "saved_request_missing",
                                 was: DirectHermesError.savedConnectionInvalid)
            }
            let intent = try Self.savedIntent(body)
            guard intent.version == 3, ManagedNotificationValidation.uuid(intent.idempotencyKey),
                  intent.instanceId == host.hostConnectionID.lowercased(),
                  intent.hostPublicKey == capabilities.hostPublicKey, intent.hostKeyId == capabilities.hostKeyId,
                  intent.profile == profile, ManagedNotificationValidation.validEnrollmentEventTypes(intent.eventTypes) else {
                throw Self.named(.savedGrantRequestDamaged, .serviceGrant, "saved_request_out_of_date",
                                 was: DirectHermesError.identityChanged)
            }
            // Unknown outcome retains these exact bytes; never generates a new key.
            grant = try await during(.serviceGrant) {
                try ManagedNotificationValidation.grant(await api.managedNotificationRequest(
                    path: Self.root, method: "POST", body: body, credentials: credentials))
            }
            try check()
            guard Set(grant.eventTypes) == Set(intent.eventTypes), grant.expiresAt == intent.expiresAt else {
                throw Self.named(.newGrantDiffers, .serviceGrant, "new_grant_differs", was: DirectHermesError.identityChanged)
            }
        }
        record.richLiveActivitySupported = (capabilities.richLiveActivitySupported ?? capabilities.producerCapabilities.richLiveActivity)
        do { try validate(grant, host: host, profile: profile, credentials: credentials) } catch {
            throw Self.named(.grantFailedChecks, .serviceGrant, "grant_checks", was: error)
        }
        guard grant.hostKeyId == capabilities.hostKeyId, grant.hostPublicKey == capabilities.hostPublicKey else {
            throw Self.named(.newGrantDiffers, .serviceGrant, "grant_key_differs", was: DirectHermesError.identityChanged)
        }

        // A grant cannot silently migrate between two configured local hosts.
        guard !ledger.enrollments.contains(where: { $0.grant?.grantId == grant.grantId
            && ($0.accountScope != host.notificationScope || $0.hostConnectionID != host.hostConnectionID) }) else {
            throw Self.named(.grantBelongsToOtherComputer, .serviceGrant, "grant_on_other_computer",
                             was: DirectHermesError.identityChanged)
        }
        record.grant = grant
        try at(.savingSetup) { try ledger.save(record) }
        let claimed = try await during(.computerEnroll) {
            try ManagedNotificationValidation.grant(await client.request("/enroll", method: "POST",
                body: ["version": .integer(1), "idempotencyKey": .string(record.enrollmentID), "grantId": .string(grant.grantId)],
                isCurrent: { (try? check()) != nil }))
        }
        try check()
        guard grant.sameAuthority(as: claimed), claimed.state == "active" else {
            throw Self.named(.claimMismatch, .computerEnroll, "claimed_grant_differs")
        }
        let observed = try await during(.computerEnroll) {
            try ManagedNotificationValidation.grant(await client.request("/enrollments/" + grant.grantId,
                method: "GET", body: nil, isCurrent: { (try? check()) != nil }))
        }
        try check()
        guard claimed == observed else { throw Self.named(.enrollmentChangedDuringCheck, .computerEnroll, "readback_differs") }
        grant = observed; record.grant = grant; record.enabled = true
        record.creationBody = nil
        try at(.savingSetup) { try ledger.save(record) }
        if agent != nil, capabilities.supportsPeerChatPreference {
            // This profile may never open a chat. Apply its phone's channel and alert choices
            // before registering the content key that makes delivery possible.
            try await during(.computerEnroll) {
                try await syncAlertPreferences(host: host, profile: profile, grant: grant, client: client,
                    workflows: capabilities.supportsWorkflowAlertPreferences, scheduledLinks: capabilities.supportsScheduledAlertLinks,
                    channels: capabilities.supportsChannelPreferences, kinds: capabilities.supportsAlertKinds,
                    isCurrent: { (try? check()) != nil })
            }
            try check()
        }
        // Quiet Hours never hold up notifications: an older plugin or a miss now is
        // retried when a chat opens or the setting changes.
        _ = try? await syncQuietHours(host: host, profile: profile, grant: grant, client: client,
                                      isCurrent: { (try? check()) != nil })
        try check()
        if capabilities.supportsSealedAlerts {
            try await during(.computerEnroll) {
                try await registerSealedRecipient(host: host, profile: profile, grant: grant, client: client,
                                                  isCurrent: { (try? check()) != nil })
            }
            try check()
        }
        // Enrollment from Settings can occur after the selected chat was already
        // opened. Subscribe that exact authenticated session now; later chats use
        // the normal onChatOpened hook, which also subscribes the chat that set up `agent`.
        if agent == nil, let chat = registry.workspace(for: host).selectedChat {
            try await during(.computerEnroll) { try await onChatOpened(host: host, chat: chat) }
            try check()
        }
        return .enabled
    }

    /// Revokes an old grant for this computer at the notification service and reads the list back.
    private func removeOldGrant(_ stale: BighelpManagedGrant, credentials: BighelpManagedNotificationCredentials,
                                check: @MainActor () throws -> Void) async throws -> [BighelpManagedGrant] {
        let body = try at(.serviceGrant) {
            try ManagedNotificationValidation.data(BighelpJSONValue.object([
                "version": .integer(2), "expectedRevision": .integer(stale.revision)]))
        }
        let deleted = try await during(.serviceGrant) {
            try ManagedNotificationValidation.grant(await api.managedNotificationRequest(
                path: Self.root + "/" + stale.grantId, method: "DELETE", body: body, credentials: credentials))
        }
        try check()
        guard deleted.grantId == stale.grantId, deleted.state == "revoked" else {
            throw Self.named(.oldGrantNotRemoved, .serviceGrant, "old_grant_not_revoked")
        }
        let listed = try await during(.serviceGrant) { try await list(credentials) }
        try check()
        guard listed.contains(where: { $0.grantId == stale.grantId && $0.state == "revoked" }) else {
            throw Self.named(.oldGrantNotRemoved, .serviceGrant, "old_grant_still_listed")
        }
        return listed
    }

    /// The grant request saved on this phone before it was sent.
    private static func savedIntent(_ body: Data) throws -> BighelpManagedGrantIntent {
        do { return try JSONDecoder().decode(BighelpManagedGrantIntent.self, from: body) } catch {
            throw named(.savedGrantRequestDamaged, .serviceGrant, "saved_request_unreadable", was: error)
        }
    }

    /// Names a failure in `work` by the step it stopped; one already named keeps its name.
    private func during<Value>(_ step: BighelpNotificationSetupStep,
                               _ work: @MainActor () async throws -> Value) async throws -> Value {
        do { return try await work() } catch { throw BighelpNotificationSetupFailure(step: step, error: error) }
    }

    private func at<Value>(_ step: BighelpNotificationSetupStep, _ work: @MainActor () throws -> Value) throws -> Value {
        do { return try work() } catch { throw BighelpNotificationSetupFailure(step: step, error: error) }
    }

    /// One of setup's own checks failed. `was` is what it used to throw, which keeps the
    /// setup state it leaves the same.
    private static func named(_ code: BighelpNotificationErrorCode, _ step: BighelpNotificationSetupStep, _ check: String,
                              was error: any Error = DirectHermesError.invalidResponse) -> BighelpNotificationSetupFailure {
        BighelpNotificationSetupFailure(code, step: step, check: check, was: error)
    }

    func ownsChat(host: BighelpConfiguredHost, client: DirectHermesConversationClient) -> Bool {
        guard let authority = client.nativeWorkspaceAuthority else {
            return !host.isIndependent && client.journal.owner?.hostIdentity == host.principalIdentity
        }
        guard let saved = try? registry.credentialVault(for: host).load(),
              saved.identity == host.principalIdentity, saved.endpoint == host.endpoint,
              let expected = saved.workspaceAuthority else { return false }
        return authority == expected && client.journal.owner?.hostIdentity == expected.cacheScopeID
    }

    /// Subscription begins only after the actual native chat has opened/recovered.
    func onChatOpened(host: BighelpConfiguredHost, chat: DirectHermesChat) async throws {
        try await onChatOpened(host: host, chat: chat, mayRepair: true)
    }

    private func onChatOpened(host: BighelpConfiguredHost, chat: DirectHermesChat, mayRepair: Bool) async throws {
        let profile = chat.client.profile; let session = chat.client.storedID
        guard ManagedNotificationValidation.coordinate(session) else { return }
        // Opening a chat never turns notifications on. A computer that has them on for one agent
        // gets this chat's agent set up too: each agent's replies alert only through its own setup.
        if ledger.record(host: host, profile: profile)?.enabled != true {
            guard await enrollAgentIfNeeded(host: host, profile: profile) else { return }
        }
        guard var record = ledger.record(host: host, profile: profile), record.enabled, !record.revokePending,
              let grant = record.grant, grant.state == "active", grant.expiresAt > timestamp else { return }
        let credentials = try self.credentials(for: host)
        guard ownsChat(host: host, client: chat.client) else { return }
        let client = try hostClient(host, profile)
        let loaded = try ManagedNotificationValidation.decode(BighelpManagedCapabilities.self,
            from: await client.request("/capabilities", method: "GET", body: nil,
                isCurrent: { (try? self.requireCurrent(host, credentials: credentials)) != nil }))
        try loaded.validate()
        guard loaded.hostKeyId == grant.hostKeyId, loaded.hostPublicKey == grant.hostPublicKey,
              loaded.managedEnrollmentSupported, loaded.supportsCompletionEnrollment else {
            throw DirectHermesError.notConnected
        }
        if loaded.supportsSealedAlerts {
            // Grants made before the host could seal alerts start sealing here.
            try await registerSealedRecipient(host: host, profile: profile, grant: grant, client: client,
                                              isCurrent: { (try? self.requireCurrent(host, credentials: credentials)) != nil })
            try requireCurrent(host, credentials: credentials)
            guard let refreshed = ledger.record(host: host, profile: profile) else { return }
            record = refreshed
        }
        if loaded.supportsPeerChatPreference {
            try await syncAlertPreferences(host: host, profile: profile, grant: grant, client: client,
                                           workflows: loaded.supportsWorkflowAlertPreferences,
                                           scheduledLinks: loaded.supportsScheduledAlertLinks,
                                           channels: loaded.supportsChannelPreferences,
                                           kinds: loaded.supportsAlertKinds,
                                           isCurrent: { (try? self.requireCurrent(host, credentials: credentials)) != nil })
            try requireCurrent(host, credentials: credentials)
        }
        // Also catches a device that moved to another time zone since it last sent them.
        _ = try? await syncQuietHours(host: host, profile: profile, grant: grant, client: client,
                                      isCurrent: { (try? self.requireCurrent(host, credentials: credentials)) != nil })
        try requireCurrent(host, credentials: credentials)
        let value: BighelpJSONValue
        do {
            value = try await client.request("/enrollments/\(grant.grantId)/sessions", method: "PUT", body: [
                "version": .integer(1), "profile": .string(profile), "sessionId": .string(session), "enabled": .boolean(true)
            ], isCurrent: { (try? self.requireCurrent(host, credentials: credentials)) != nil })
        } catch DirectHostNotificationError.rejected(let status, let code)
                    where (status == 403 || status == 404) && code.hasPrefix("notification_") {
            // The computer no longer holds this setup: set it up again, then subscribe this chat.
            guard mayRepair, await repairIfDropped(host: host, force: true) else {
                throw DirectHostNotificationError.rejected(status: status, code: code)
            }
            return try await onChatOpened(host: host, chat: chat, mayRepair: false)
        }
        try requireCurrent(host, credentials: credentials)
        guard let object = value.object, object["grantId"]?.string == grant.grantId,
              object["profile"]?.string == profile, object["sessionId"]?.string == session,
              object["sessionReference"]?.string == ManagedNotificationValidation.sessionReference(profile: profile, session: session),
              object["enabled"]?.boolean == true, chat.client.storedID == session,
              let current = ledger.record(host: host, profile: profile), current.enabled,
              current.grant == grant, !current.revokePending else {
            throw Self.named(.chatAlertsUnconfirmed, .computerEnroll, "chat_subscription_differs")
        }
        record = current; record.subscriptions.insert(session); try ledger.save(record)
    }

    /// Asks the computer about each of this phone's setups there and, if it no longer holds one, sets
    /// notifications up again by itself: the cleanup of Set Up Again, then each agent that had them on.
    /// A computer that removed a grant (the service said it was unknown, retired or changed) kept the
    /// phone believing it was set up, and its replies stopped alerting until someone tapped Set Up Again.
    /// Checks a computer at most once every `repairCheckInterval`, unless `force` (a refusal just seen).
    @discardableResult
    func repairIfDropped(host: BighelpConfiguredHost, force: Bool = false) async -> Bool {
        let key = host.notificationScope + ":" + host.hostConnectionID
        guard !turnOffPending, !repairing.contains(key) else { return false }
        let records = ledger.enrollments.filter {
            $0.accountScope == host.notificationScope && $0.hostConnectionID == host.hostConnectionID
                && $0.enabled && !$0.revokePending && $0.grant != nil
        }
        guard !records.isEmpty else { return false }
        let checkedAt = now()
        if !force, let last = repairChecks[key], checkedAt.timeIntervalSince(last) < Self.repairCheckInterval { return false }
        repairChecks[key] = checkedAt
        repairing.insert(key)
        defer { repairing.remove(key) }
        var dropped: String?
        for record in records {
            guard let grant = record.grant, let client = try? hostClient(host, record.profile) else { continue }
            do {
                _ = try await client.request("/enrollments/" + grant.grantId, method: "GET", body: nil, isCurrent: { true })
            } catch DirectHostNotificationError.rejected(let status, let code)
                        where (status == 403 || status == 404) && code.hasPrefix("notification_") {
                dropped = code
                break
            } catch {
                // Offline, a reconnect, an older plugin: nothing says the setup is gone.
            }
        }
        guard let dropped, let connection = try? registry.credentialVault(for: host).load() else { return false }
        Self.repairLog.notice("The computer dropped this phone's notification setup (\(dropped, privacy: .public)); setting up again")
        let profiles = records.map(\.profile)
        await resetHost(host)
        var repaired = false
        for profile in profiles {
            do {
                repaired = try await enroll(host: host, connection: connection, agent: profile,
                                            isCurrent: { !Task.isCancelled }) == .enabled || repaired
            } catch let failure as BighelpNotificationSetupFailure {
                failure.log()
            } catch {}
        }
        if repaired, var current = registry.hosts.first(where: { $0.id == host.id }) {
            current.notificationState = .enabled
            try? registry.update(current)
        }
        return repaired
    }

    /// The computers this phone has notifications on for.
    func hostsWithNotifications() -> [BighelpConfiguredHost] {
        registry.hosts.filter { host in
            ledger.enrollments.contains {
                $0.accountScope == host.notificationScope && $0.hostConnectionID == host.hostConnectionID && $0.enabled
            }
        }
    }

    static let repairCheckInterval: TimeInterval = 3_600
    private static let repairLog = Logger(subsystem: "app.loopdy.mobile", category: "NotificationSetup")

    /// Sets up `profile` on `host` when the phone has notifications on for another agent there.
    /// The computer keeps one notification journal per agent, and an agent's replies alert only
    /// through a grant in its own: set up for the agent in use, a second agent's chats stayed
    /// silent, and its Live Activities never moved. True once the agent is set up.
    private func enrollAgentIfNeeded(host: BighelpConfiguredHost, profile: String) async -> Bool {
        guard ManagedNotificationValidation.profile(profile), !turnOffPending,
              ledger.record(host: host, profile: profile)?.revokePending != true,
              ledger.enrollments.contains(where: {
                  $0.accountScope == host.notificationScope && $0.hostConnectionID == host.hostConnectionID
                      && $0.profile != profile && $0.enabled && !$0.revokePending
                      && $0.grant.map { $0.state == "active" && $0.expiresAt > timestamp } == true
              }),
              let connection = try? registry.credentialVault(for: host).load() else { return false }
        do {
            let result = try await enroll(host: host, connection: connection, agent: profile,
                                          isCurrent: { !Task.isCancelled })
            return result == .enabled && ledger.record(host: host, profile: profile)?.enabled == true
        } catch let failure as BighelpNotificationSetupFailure {
            failure.log()
        } catch {}
        return false
    }

    /// Peer chats (agents talking to each other) alert this phone only when it turned them on; each
    /// kind of workflow alert unless it turned that off (hosts with `preferences.workflows`). Hosts with
    /// `preferences.scheduledLinks` hear that this phone opens a scheduled task's alert in its job's
    /// chat or on the job (`BighelpScheduledAlertLinks`). Hosts with `preferences.channels` get this
    /// phone's channel rules (`BighelpChannelAlerts`), and hosts with `preferences.kinds` its Scheduled tasks,
    /// Deliveries and Group chats switches (`BighelpAlertKinds`).
    /// Sent only when the host's confirmed choices differ from this phone's.
    private func syncAlertPreferences(host: BighelpConfiguredHost, profile: String, grant: BighelpManagedGrant,
                                      client: any DirectHostNotificationServing, workflows: Bool, scheduledLinks: Bool,
                                      channels: Bool, kinds: Bool,
                                      isCurrent: @escaping @MainActor () -> Bool) async throws {
        let wanted = BighelpPeerChatAlerts.isOn
        let wantedWorkflows = workflows ? BighelpWorkflowAlerts.current : nil
        let wantedChannels = channels ? BighelpChannelAlerts.current() : nil
        let wantedKinds = kinds ? BighelpAlertKinds.current : nil
        let record = ledger.record(host: host, profile: profile)
        // Asked once per grant: a new grant on the host starts without it.
        let sendsLinks = scheduledLinks && record?.scheduledLinksGrantID != grant.grantId
        guard record?.peerChatsAlert != wanted || sendsLinks
                || (wantedWorkflows != nil && record?.workflowAlertsSent != wantedWorkflows)
                || (wantedChannels != nil && record?.channelAlertsSent != wantedChannels)
                || (wantedKinds != nil && record?.alertKindsSent != wantedKinds) else { return }
        var body: [String: BighelpJSONValue] = ["version": .integer(1), "peerChats": .boolean(wanted)]
        if let wantedWorkflows { body["workflows"] = .object(wantedWorkflows.mapValues(BighelpJSONValue.boolean)) }
        if scheduledLinks { body["scheduledLinks"] = .boolean(true) }
        if let wantedChannels { body["channels"] = wantedChannels.body }
        if let wantedKinds { body["kinds"] = .object(wantedKinds.mapValues(BighelpJSONValue.boolean)) }
        let value = try await client.request("/enrollments/\(grant.grantId)/preferences", method: "PUT", body: body,
                                             isCurrent: isCurrent)
        let confirmed = value.object?["workflows"]?.object?.compactMapValues(\.boolean)
        guard isCurrent(), value.object?["peerChats"]?.boolean == wanted,
              wantedWorkflows == nil || confirmed == wantedWorkflows,
              wantedChannels == nil || BighelpChannelAlerts.Rules(value.object?["channels"]) == wantedChannels,
              wantedKinds == nil || value.object?["kinds"]?.object?.compactMapValues(\.boolean) == wantedKinds,
              !scheduledLinks || value.object?["scheduledLinks"]?.boolean == true,
              var current = ledger.record(host: host, profile: profile), current.grant == grant else {
            throw DirectHermesError.invalidResponse
        }
        current.peerChatsAlert = wanted
        if let wantedWorkflows { current.workflowAlertsSent = wantedWorkflows }
        if let wantedChannels { current.channelAlertsSent = wantedChannels }
        if let wantedKinds { current.alertKindsSent = wantedKinds }
        if scheduledLinks { current.scheduledLinksGrantID = grant.grantId }
        try ledger.save(current)
    }

    /// Settings › Notifications › Peer chats, an alert kind or Workflows changed: tell every computer with
    /// notifications on.
    /// A computer that can't be reached now gets it the next time a chat opens there.
    func applyAlertPreferences() async {
        for record in ledger.enrollments where record.enabled && !record.revokePending {
            guard let grant = record.grant, grant.state == "active", grant.expiresAt > timestamp,
                  let host = registry.hosts.first(where: {
                      $0.hostConnectionID == record.hostConnectionID && $0.notificationScope == record.accountScope
                  }),
                  let credentials = try? self.credentials(for: host),
                  let client = try? hostClient(host, record.profile) else { continue }
            let isCurrent: @MainActor () -> Bool = { (try? self.requireCurrent(host, credentials: credentials)) != nil }
            guard let raw = try? await client.request("/capabilities", method: "GET", body: nil, isCurrent: isCurrent),
                  let loaded = try? ManagedNotificationValidation.decode(BighelpManagedCapabilities.self, from: raw),
                  loaded.supportsPeerChatPreference else { continue }
            try? await syncAlertPreferences(host: host, profile: record.profile, grant: grant, client: client,
                                            workflows: loaded.supportsWorkflowAlertPreferences,
                                            scheduledLinks: loaded.supportsScheduledAlertLinks,
                                            channels: loaded.supportsChannelPreferences,
                                            kinds: loaded.supportsAlertKinds, isCurrent: isCurrent)
        }
    }

    /// The channels each computer with notifications on reports for its agents (plugin 3.27.0+), one list.
    /// A computer that can't be reached or has an older plugin adds none.
    func notificationChannels() async -> [BighelpChannelAlerts.Channel] {
        var lists: [[BighelpChannelAlerts.Channel]] = []
        for record in ledger.enrollments where record.enabled && !record.revokePending {
            guard let grant = record.grant, grant.state == "active", grant.expiresAt > timestamp,
                  let host = registry.hosts.first(where: {
                      $0.hostConnectionID == record.hostConnectionID && $0.notificationScope == record.accountScope
                  }),
                  let credentials = try? self.credentials(for: host),
                  let client = try? hostClient(host, record.profile) else { continue }
            let isCurrent: @MainActor () -> Bool = { (try? self.requireCurrent(host, credentials: credentials)) != nil }
            guard let raw = try? await client.request("/capabilities", method: "GET", body: nil, isCurrent: isCurrent),
                  let loaded = try? ManagedNotificationValidation.decode(BighelpManagedCapabilities.self, from: raw),
                  loaded.supportsChannelPreferences,
                  let value = try? await client.request("/enrollments/\(grant.grantId)/channels", method: "GET",
                                                        body: nil, isCurrent: isCurrent),
                  isCurrent(), let found = value.object?["channels"]?.array else { continue }
            lists.append(found.prefix(BighelpChannelAlerts.maximumChoices).compactMap { item in
                guard let id = item.object?["id"]?.string, let name = item.object?["name"]?.string else { return nil }
                return BighelpChannelAlerts.Channel(id: id, name: name)
            })
        }
        return BighelpChannelAlerts.merged(lists)
    }

    /// Quiet Hours: the window this device keeps and its own time zone, so the computer
    /// skips alerts by the device's clock. Sent only when the computer's confirmed copy differs.
    /// Returns false when the computer's plugin doesn't have Quiet Hours yet.
    @discardableResult
    private func syncQuietHours(host: BighelpConfiguredHost, profile: String, grant: BighelpManagedGrant,
                                client: any DirectHostNotificationServing,
                                isCurrent: @escaping @MainActor () -> Bool) async throws -> Bool {
        let wanted = BighelpQuietHours.Sent(quietHours: BighelpQuietHours.load(defaults),
                                            timeZone: BighelpQuietHours.timeZoneID())
        let sent = ledger.record(host: host, profile: profile)?.quietHoursSent
        // A host without a window already sends everything: off and never sent needs no request.
        guard sent != wanted, sent != nil || wanted.quietHours.enabled else { return true }
        let value: BighelpJSONValue
        do {
            value = try await client.nativeRequest(
                BighelpQuietHours.route, feature: BighelpQuietHours.feature,
                body: wanted.quietHours.body(grantID: grant.grantId, timeZone: wanted.timeZone), isCurrent: isCurrent)
        } catch DirectHostNotificationError.featureUnavailable {
            return false
        }
        let confirmed = value.object?["quietHours"]?.object
        guard isCurrent(), value.object?["grantId"]?.string == grant.grantId,
              confirmed?["enabled"]?.boolean == wanted.quietHours.enabled,
              confirmed?["startMinute"]?.integer == wanted.quietHours.startMinute,
              confirmed?["endMinute"]?.integer == wanted.quietHours.endMinute,
              confirmed?["timeZone"]?.string == wanted.timeZone,
              var current = ledger.record(host: host, profile: profile), current.grant == grant else {
            throw DirectHermesError.invalidResponse
        }
        current.quietHoursSent = wanted
        try ledger.save(current)
        return true
    }

    /// Settings › Notifications › Quiet hours changed: tell every computer with notifications on.
    /// A computer that can't be reached now gets it the next time a chat opens there.
    func applyQuietHours() async -> BighelpQuietHoursSyncResult {
        var outdated: [String] = []
        for record in ledger.enrollments where record.enabled && !record.revokePending {
            guard let grant = record.grant, grant.state == "active", grant.expiresAt > timestamp,
                  let host = registry.hosts.first(where: {
                      $0.hostConnectionID == record.hostConnectionID && $0.notificationScope == record.accountScope
                  }),
                  let credentials = try? self.credentials(for: host),
                  let client = try? hostClient(host, record.profile) else { continue }
            let isCurrent: @MainActor () -> Bool = { (try? self.requireCurrent(host, credentials: credentials)) != nil }
            if (try? await syncQuietHours(host: host, profile: record.profile, grant: grant, client: client,
                                          isCurrent: isCurrent)) == false, !outdated.contains(host.name) {
                outdated.append(host.name)
            }
        }
        return BighelpQuietHoursSyncResult(needsPluginUpdate: outdated)
    }


    /// Gives the host this phone's sealed-alert key, directly and never through the
    /// notification service, and pins the host key that signs the sealed alerts.
    private func registerSealedRecipient(host: BighelpConfiguredHost, profile: String, grant: BighelpManagedGrant,
                                         client: any DirectHostNotificationServing,
                                         isCurrent: @escaping @MainActor () -> Bool) async throws {
        let key = try BighelpSealedAlertRecipient.key(store: sealedRecipientKeys)
        let keyID = BighelpSealedAlert.keyID(key.publicKey.x963Representation)
        let sender = BighelpSealedAlertSender(grantID: grant.grantId, hostKeyID: grant.hostKeyId,
                                              hostPublicKey: grant.hostPublicKey, expiresAt: grant.expiresAt)
        // Trust first: an alert sealed the moment the key lands must already open.
        try sealedSenders.upsert(sender, now: timestamp)
        guard ledger.record(host: host, profile: profile)?.sealedRecipientKeyID != keyID else { return }
        let value = try await client.request("/enrollments/\(grant.grantId)/recipient-key", method: "PUT", body: [
            "version": .integer(1), "publicKey": .string(BighelpSealedAlertRecipient.publicKey(key))
        ], isCurrent: isCurrent)
        guard isCurrent() else { throw DirectHermesError.secureStorageChanged }
        guard value.object?["recipientKeyId"]?.string == keyID,
              var current = ledger.record(host: host, profile: profile), current.grant == grant else {
            throw Self.named(.recipientKeyUnconfirmed, .computerEnroll, "recipient_key_differs")
        }
        current.sealedRecipientKeyID = keyID
        try ledger.save(current)
    }

    /// This device's grants on a computer that can send it sealed alerts straight
    /// away while bighelp is open: on, current, with its key registered and the
    /// computer's signing key pinned here.
    func liveAlertGrants(host: BighelpConfiguredHost) -> [BighelpLiveAlertListener.Grant] {
        ledger.enrollments.compactMap { record -> BighelpLiveAlertListener.Grant? in
            guard record.accountScope == host.notificationScope, record.hostConnectionID == host.hostConnectionID,
                  record.enabled, !record.revokePending, let grant = record.grant, grant.state == "active",
                  grant.expiresAt > timestamp, let keyID = record.sealedRecipientKeyID,
                  (try? sealedSenders.sender(grantID: grant.grantId, now: timestamp)) != nil else { return nil }
            return BighelpLiveAlertListener.Grant(grantID: grant.grantId, recipientKeyID: keyID)
        }
    }

    func receive(host: BighelpConfiguredHost, event: DirectHermesEvent) async {
        // Every event of a streaming answer comes through here: ask for the observer first, because
        // the credentials check reads the Keychain.
        guard let nativeEventObserver, (try? credentials(for: host)) != nil else { return }
        await nativeEventObserver(host, event)
    }

    /// The event coordinate comes from the BuzzKit/APNs payload, but authority is
    /// re-established from the local grant ledger and authenticated host readback.
    /// The computer an alert came from, from what's saved on the phone (its grant), without asking it.
    func host(forEvent eventID: String, eventType: String) -> BighelpConfiguredHost? {
        let pieces = eventID.split(separator: ":", omittingEmptySubsequences: false)
        guard pieces.count == 2, ManagedNotificationValidation.eventTypes.contains(eventType) else { return nil }
        let matches = ledger.enrollments.filter { record in
            record.enabled && !record.revokePending && record.grant?.grantId == String(pieces[0])
                && record.grant?.eventTypes.contains(eventType) == true
        }
        guard matches.count == 1, let record = matches.first else { return nil }
        return registry.hosts.first {
            $0.notificationScope == record.accountScope && $0.hostConnectionID == record.hostConnectionID
        }
    }

    struct VerifiedEvent: Equatable, Sendable {
        let hostID: UUID
        let hostName: String
        let profile: String
        let detail: BighelpManagedEventDetail
    }

    /// Confirms that the exact grant, host binding, credentials, and expiry for a previously
    /// verified managed event are still active right before navigating to its run or summary.
    func isVerifiedEventStillAuthorized(
        eventID: String,
        eventType: String,
        hostID: UUID,
        profile: String
    ) -> Bool {
        let pieces = eventID.split(separator: ":", omittingEmptySubsequences: false)
        guard pieces.count == 2 else { return false }
        let grantID = String(pieces[0])
        guard let host = registry.hosts.first(where: { $0.id == hostID }),
              let credentials = try? self.credentials(for: host),
              (try? requireCurrent(host, credentials: credentials)) != nil else {
            return false
        }
        return ledger.enrollments.contains { record in
            record.accountScope == host.notificationScope
                && record.hostConnectionID == host.hostConnectionID
                && record.profile == profile
                && record.enabled
                && !record.revokePending
                && record.grant?.grantId == grantID
                && record.grant?.state == "active"
                && record.grant?.eventTypes.contains(eventType) == true
                && (record.grant?.expiresAt ?? 0) > timestamp
        }
    }

    func fetchVerifiedEvent(
        eventID: String,
        eventType: String,
        isCurrent: @escaping @MainActor () -> Bool
    ) async throws -> VerifiedEvent {
        let navigation = UUID(); opening = navigation
        defer { if opening == navigation { opening = nil } }
        let verified = try await verifyEvent(eventID: eventID, eventType: eventType, navigation: navigation, isCurrent: isCurrent)
        return VerifiedEvent(
            hostID: verified.host.id,
            hostName: verified.host.name,
            profile: verified.detail.profile,
            detail: verified.detail
        )
    }

    private func verifyEvent(
        eventID: String,
        eventType: String,
        navigation: UUID,
        isCurrent: @escaping @MainActor () -> Bool
    ) async throws -> (host: BighelpConfiguredHost, credentials: BighelpManagedNotificationCredentials, detail: BighelpManagedEventDetail) {
        let pieces = eventID.split(separator: ":", omittingEmptySubsequences: false)
        guard pieces.count == 2, ManagedNotificationValidation.uuid(String(pieces[0])), pieces[1].utf8.count == 64,
              pieces[1].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              ManagedNotificationValidation.eventTypes.contains(eventType) else { throw DirectHermesError.invalidResponse }
        let matches = ledger.enrollments.filter { record in
            record.enabled && !record.revokePending && record.grant?.grantId == String(pieces[0])
                && record.grant?.eventTypes.contains(eventType) == true
                && (record.grant?.expiresAt ?? 0) > timestamp
        }
        guard matches.count == 1, let record = matches.first,
              let host = registry.hosts.first(where: {
                  $0.notificationScope == record.accountScope
                      && $0.hostConnectionID == record.hostConnectionID
              }) else { throw DirectHermesError.invalidCredentials }
        let credentials = try self.credentials(for: host)
        let generation = registry.generation
        @MainActor func check() throws {
            try requireCurrent(host, credentials: credentials)
            guard isCurrent(), opening == navigation, registry.generation == generation else { throw DirectHermesError.secureStorageChanged }
        }
        let client = try hostClient(host, record.profile)
        guard let activeGrant = record.grant else { throw DirectHermesError.invalidCredentials }
        let response = try await client.request("/enrollments/\(activeGrant.grantId)/events/\(eventID)", method: "GET", body: nil,
            isCurrent: { (try? check()) != nil })
        try check()
        guard let value = response.object?["event"] else { throw DirectHermesError.invalidResponse }
        let detail = try ManagedNotificationValidation.decode(BighelpManagedEventDetail.self, from: value)
        let expectedContentKind = eventType == "approval.required" ? "approval"
            : eventType == "clarification.required" ? "clarification"
            : eventType.hasPrefix("scheduled.") ? "scheduled"
            : eventType.hasPrefix("subagent.") ? "subagent"
            : eventType == "session.failed" ? "failure" : "reply"
        guard detail.eventId == eventID, detail.eventType == eventType, detail.profile == record.profile,
              ManagedNotificationValidation.coordinate(detail.sessionId), ManagedNotificationValidation.coordinate(detail.turnId),
              detail.agent.id == detail.profile, !detail.agent.name.isEmpty, detail.agent.name.utf8.count <= 80,
              detail.agent.avatarSha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              !detail.content.text.isEmpty, detail.content.text.count <= 1_600,
              detail.content.kind == expectedContentKind,
              detail.occurredAt >= (record.grant?.createdAt ?? Int.max),
              detail.occurredAt <= min(timestamp + 120, record.grant?.expiresAt ?? 0) else { throw DirectHermesError.invalidResponse }
        return (host: host, credentials: credentials, detail: detail)
    }

    func openVerifiedEvent(eventID: String, eventType: String,
                           isCurrent: @escaping @MainActor () -> Bool) async throws -> DirectHermesChat {
        let navigation = UUID(); opening = navigation
        defer { if opening == navigation { opening = nil } }
        let verified = try await verifyEvent(eventID: eventID, eventType: eventType, navigation: navigation, isCurrent: isCurrent)
        let host = verified.host
        let credentials = verified.credentials
        let detail = verified.detail
        registry.select(host.id)
        guard registry.selectedHostID == host.id else { throw DirectHermesError.secureStorageChanged }
        let selectedGeneration = registry.generation
        let workspace = registry.workspace(for: host)
        if !workspace.isConnected { await workspace.reconnect() }
        try requireCurrent(host, credentials: credentials)
        guard isCurrent(), opening == navigation, registry.generation == selectedGeneration, registry.selectedHostID == host.id,
              workspace.isConnected else { throw DirectHermesError.notConnected }
        return try await workspace.visiting(profile: detail.profile) {
            await workspace.loadSessions()
            try requireCurrent(host, credentials: credentials)
            guard isCurrent(), opening == navigation, registry.generation == selectedGeneration,
                  workspace.selectedProfile == detail.profile,
                  let summary = workspace.sessions.first(where: { $0.storedID == detail.sessionId && $0.profile == detail.profile }),
                  summary.supportsNativeResume else { throw DirectHermesError.invalidResponse }
            await workspace.openSession(summary)
            try requireCurrent(host, credentials: credentials)
            guard isCurrent(), opening == navigation, registry.generation == selectedGeneration, registry.selectedHostID == host.id,
                  let chat = workspace.selectedChat, chat.client.profile == detail.profile,
                  chat.client.storedID == detail.sessionId else { throw DirectHermesError.invalidResponse }
            return chat
        }
    }

    /// Synchronous removal preserves cloud revoke intent before local retirement.
    /// Main may await revoke(host:) first; offline removal still stops local use.
    func removeLocalEnrollment(host: BighelpConfiguredHost) throws {
        let grants = ledger.enrollments.filter {
            $0.accountScope == host.notificationScope && $0.hostConnectionID == host.hostConnectionID
        }.compactMap { $0.grant?.grantId }
        try? sealedSenders.remove(grantIDs: Set(grants))
        try ledger.retire(host: host)
        retiredHosts.insert(host.notificationScope + ":" + host.hostConnectionID)
        activityRuntime?.retire(host: host)

    }

    func revoke(host: BighelpConfiguredHost) async throws {
        _ = try credentials(for: host)
        try removeLocalEnrollment(host: host)
        try await reconcilePendingRevocations()
    }

    /// Account-signed revocation needs no host credential/socket. Invoke on account
    /// readiness and explicit retry, including after a host was removed offline.
    func reconcilePendingRevocations() async throws {
        guard !revocationInFlight else { throw DirectHermesError.tooManyRequests }
        revocationInFlight = true; defer { revocationInFlight = false }
        guard let credentials = try identity.current() else { return }
        let scope = ManagedNotificationValidation.digest(credentials.deviceID + ":" + String(credentials.authorizationEpoch))
        for var record in ledger.enrollments where record.accountScope == scope && record.revokePending {
            if record.grant == nil, let originalBody = record.creationBody {
                // Resolve the original idempotency key, including a lost create
                // response. Never drop an unknown grant just because host removal
                // happened before its ID reached the phone.
                guard try identity.current() == credentials else { throw DirectHermesError.secureStorageChanged }
                let intent = try JSONDecoder().decode(BighelpManagedGrantIntent.self, from: originalBody)
                guard [2, 3].contains(intent.version), intent.profile == record.profile,
                      intent.instanceId == nil || intent.instanceId == record.hostConnectionID.lowercased() else {
                    throw DirectHermesError.savedConnectionInvalid
                }
                let candidates = try await list(credentials)
                guard try identity.current() == credentials else { throw DirectHermesError.secureStorageChanged }
                let matches = candidates.filter { $0.profile == intent.profile && $0.hostKeyId == intent.hostKeyId
                    && $0.hostPublicKey == intent.hostPublicKey && $0.expiresAt == intent.expiresAt
                    && (intent.instanceId == nil || $0.instanceId == intent.instanceId)
                    && $0.authorizationEpoch == credentials.authorizationEpoch }
                if matches.count == 1 { record.grant = matches[0] }
                else {
                    guard matches.isEmpty else { throw DirectHermesError.invalidResponse }
                    record.grant = try ManagedNotificationValidation.grant(await api.managedNotificationRequest(
                        path: Self.root, method: "POST", body: originalBody, credentials: credentials))
                    guard try identity.current() == credentials else { throw DirectHermesError.secureStorageChanged }
                }
                guard ledger.enrollments.contains(where: { $0.accountScope == record.accountScope
                    && $0.hostConnectionID == record.hostConnectionID && $0.profile == record.profile
                    && $0.revokePending && $0.creationBody == originalBody && $0.grant == nil }) else { continue }
                try ledger.save(record)
            }
            guard let grant = record.grant else { continue }
            guard try identity.current() == credentials else { throw DirectHermesError.secureStorageChanged }
            let body = try ManagedNotificationValidation.data(BighelpJSONValue.object([
                "version": .integer(2), "expectedRevision": .integer(grant.revision)]))
            let deleted = try ManagedNotificationValidation.grant(await api.managedNotificationRequest(
                path: Self.root + "/" + grant.grantId, method: "DELETE", body: body, credentials: credentials))
            guard try identity.current() == credentials, deleted.grantId == grant.grantId, deleted.state == "revoked" else {
                throw DirectHermesError.secureStorageChanged
            }
            let readback = try await list(credentials)
            guard try identity.current() == credentials, readback.contains(where: { $0.grantId == grant.grantId && $0.state == "revoked" }) else {
                throw DirectHermesError.invalidResponse
            }
            guard ledger.enrollments.contains(where: { $0.accountScope == record.accountScope
                && $0.hostConnectionID == record.hostConnectionID && $0.profile == record.profile
                && $0.revokePending && $0.grant?.grantId == grant.grantId }) else { continue }
            record.grant = deleted; record.revokePending = false; record.enabled = false; record.creationBody = nil
            try ledger.save(record)
            for owner in ledger.activities where owner.grantID == grant.grantId { try activityKeys.remove(owner.relayActivityID) }
        }
    }

    /// Fence old callbacks synchronously before changing registry/vault ownership.
    /// Cloud device/account revocation belongs to the existing account flow.
    func retireForAccountBoundary() {
        opening = nil
        for host in registry.hosts {
            retiredHosts.insert(host.notificationScope + ":" + host.hostConnectionID)
            activityRuntime?.retire(host: host)
        }
    }
    // MARK: Setting up a computer again

    /// A computer's Set Up Again: its notification setup cleared on every side, however
    /// far an earlier one got, so the next starts clean. The computer deletes this
    /// device's enrollments, the notification service revokes their grants (and any it
    /// holds for this computer that this device lost track of), and this device forgets
    /// them. What's out of reach is retried later and never blocks the new setup.
    func resetHost(_ host: BighelpConfiguredHost) async {
        let grants = Set(ledger.enrollments.filter {
            $0.accountScope == host.notificationScope && $0.hostConnectionID == host.hostConnectionID
        }.compactMap(Self.cleanupEntry))
        if !grants.isEmpty {
            var cleanups = pendingHostCleanups
            cleanups[host.id.uuidString, default: []].formUnion(grants)
            pendingHostCleanups = cleanups
            if !(await retryPendingHostCleanups()).isEmpty {
                Self.noteReset(.setUpAgainComputerKeptCopy, .check("computer_kept_copy"))
            }
        }
        do { try removeLocalEnrollment(host: host) } catch { Self.noteReset(.setUpAgainCouldNotClearPhone, error) }
        do { try await reconcilePendingRevocations() } catch { Self.noteReset(.setUpAgainServiceKeptGrant, error) }
        await revokeUntrackedGrants(for: host)
        do { try ledger.forget(host: host) } catch { Self.noteReset(.setUpAgainCouldNotClearPhone, error) }
        retiredHosts.remove(host.notificationScope + ":" + host.hostConnectionID)
        guard var current = registry.hosts.first(where: { $0.id == host.id }) else { return }
        current.notificationState = .notConfigured
        current.notificationBinding = nil
        // An install or toggle never confirmed would hold setup at "Couldn't confirm".
        if current.pluginIntent?.phase != .verified { current.pluginIntent = nil }
        do { try registry.update(current) } catch { Self.noteReset(.setUpAgainCouldNotClearPhone, error) }
    }

    /// Set Up Again never stops for what it can't clear: it's retried later or replaced by the
    /// next setup. The log still names it.
    private static func noteReset(_ code: BighelpNotificationErrorCode, _ error: any Error) {
        noteReset(code, BighelpNotificationErrorKind(error))
    }

    private static func noteReset(_ code: BighelpNotificationErrorCode, _ kind: BighelpNotificationErrorKind) {
        BighelpNotificationSetupFailure(code, step: .setUpAgain, kind: kind, state: .notConfigured).log()
    }

    /// Grants the notification service holds for this computer with no record here,
    /// from a setup cut off before it saved one.
    private func revokeUntrackedGrants(for host: BighelpConfiguredHost) async {
        let listed: [BighelpManagedGrant]
        let credentials: BighelpManagedNotificationCredentials
        do {
            guard let current = try identity.current() else { return }
            credentials = current
            listed = try await list(current)
        } catch {
            Self.noteReset(.setUpAgainCouldNotListGrants, error)
            return
        }
        for grant in listed where grant.instanceId == host.hostConnectionID.lowercased()
            && grant.authorizationEpoch == credentials.authorizationEpoch && grant.state != "revoked" {
            guard let body = try? ManagedNotificationValidation.data(BighelpJSONValue.object([
                "version": .integer(2), "expectedRevision": .integer(grant.revision)])) else { continue }
            do {
                _ = try await api.managedNotificationRequest(path: Self.root + "/" + grant.grantId, method: "DELETE",
                                                             body: body, credentials: credentials)
            } catch {
                Self.noteReset(.setUpAgainServiceKeptGrant, error)
            }
        }
    }

    // MARK: Turn off notifications

    /// Anything left to turn off: an identity, grants, a host marked enabled,
    /// or a turn-off still finishing.
    var hasNotificationData: Bool {
        (try? identity.current()) != nil || !ledger.enrollments.isEmpty || turnOffPending
            || !pendingHostCleanups.isEmpty
            || registry.hosts.contains { $0.notificationBinding != nil || $0.notificationState != .notConfigured }
    }

    /// Settings › Notifications › Turn off. Leaves this device as if
    /// notifications were never turned on: every host deletes its copy, the
    /// notification service revokes every grant and this installation (which
    /// deletes the BuzzKit subscriber, its devices and preferences), and the
    /// keys, ledger and per-host flags on this device go. A host that can't be
    /// reached is listed and retried later; it can no longer send anything.
    func turnOffNotifications(
        progress: @MainActor (BighelpNotificationTurnOffStep) -> Void = { _ in }
    ) async throws -> BighelpNotificationTurnOffResult {
        // Durable first: until the service confirms, launch and foreground
        // recovery finish the turn-off instead of identifying again.
        defaults.set(true, forKey: Self.turnOffPendingKey)
        var cleanups = pendingHostCleanups
        for host in registry.hosts {
            let grants = ledger.enrollments.filter {
                $0.accountScope == host.notificationScope && $0.hostConnectionID == host.hostConnectionID
            }.compactMap(Self.cleanupEntry)
            if !grants.isEmpty { cleanups[host.id.uuidString, default: []].formUnion(grants) }
        }
        pendingHostCleanups = cleanups

        // This device stops using notifications at once.
        retireForAccountBoundary()
        for host in registry.hosts { try ledger.retire(host: host) }
        await activityRuntime?.resetForAccountBoundary()
        await buzzKit.retireIdentityForLocalErasure()

        progress(.hosts)
        let unreachable = await retryPendingHostCleanups()

        progress(.service)
        do {
            try await reconcilePendingRevocations()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Revoking the installation below revokes every grant it holds.
        }
        // The service drops this phone's push addresses with the installation below; asking first
        // also clears them if revoking is out of reach. Best effort.
        await pushRegistrar?.removeAll()
        let erasure = try await identity.erase()

        progress(.device)
        try ledger.erase()
        try? sealedRecipientKeys.remove()
        try? sealedSenders.removeAll()
        try? activityKeys.removeAll()
        for var host in registry.hosts where host.notificationBinding != nil || host.notificationState != .notConfigured {
            host.notificationBinding = nil
            host.notificationState = .notConfigured
            try registry.update(host)
        }
        retiredHosts.removeAll()
        defaults.removeObject(forKey: Self.turnOffPendingKey)
        return BighelpNotificationTurnOffResult(unreachableHosts: unreachable,
                                                registrationLeftOnService: erasure == .removedHereOnly)
    }

    /// A turn-off the notification service hasn't confirmed yet.
    var turnOffPending: Bool { defaults.bool(forKey: Self.turnOffPendingKey) }

    /// Asks each host still holding this device's notification data to delete
    /// it. Returns the names of hosts that couldn't be reached; they stay on
    /// the list for the next try. Hosts no longer configured are dropped.
    @discardableResult
    func retryPendingHostCleanups() async -> [String] {
        var remaining: [String: Set<String>] = [:]
        var unreachable: [String] = []
        for (hostID, grants) in pendingHostCleanups.sorted(by: { $0.key < $1.key }) {
            guard let host = registry.hosts.first(where: { $0.id.uuidString == hostID }) else { continue }
            var left = Set<String>()
            for entry in grants.sorted() {
                // An entry from before agents had their own setups names no agent: it's the dashboard's own.
                let (grant, profile) = Self.cleanupParts(entry)
                do {
                    let client = try hostClient(host, profile)
                    let removed = try await client.request("/enrollments/\(grant)", method: "DELETE", body: nil,
                                                           isCurrent: { true })
                    guard removed.object?["grantId"]?.string == grant,
                          removed.object?["state"]?.string == "removed" else { throw DirectHermesError.invalidResponse }
                } catch {
                    left.insert(entry)
                }
            }
            if !left.isEmpty {
                remaining[hostID] = left
                unreachable.append(host.name)
            }
        }
        pendingHostCleanups = remaining
        return unreachable
    }

    /// Names of hosts that still have to delete this device's notification data.
    var hostsAwaitingCleanup: [String] {
        let ids = Set(pendingHostCleanups.keys)
        return registry.hosts.filter { ids.contains($0.id.uuidString) }.map(\.name)
    }

    private var pendingHostCleanups: [String: Set<String>] {
        get {
            let stored = defaults.dictionary(forKey: Self.pendingHostCleanupKey) as? [String: [String]] ?? [:]
            return stored.reduce(into: [:]) { result, entry in
                guard UUID(uuidString: entry.key) != nil else { return }
                let grants = Set(entry.value.filter { ManagedNotificationValidation.uuid(Self.cleanupParts($0).grant) })
                if !grants.isEmpty { result[entry.key] = grants }
            }
        }
        set {
            if newValue.isEmpty { defaults.removeObject(forKey: Self.pendingHostCleanupKey) }
            else { defaults.set(newValue.mapValues { $0.sorted() }, forKey: Self.pendingHostCleanupKey) }
        }
    }

    /// A grant the computer still has to delete, with the agent whose journal holds it: `grant@agent`.
    private static func cleanupEntry(_ record: BighelpManagedEnrollmentRecord) -> String? {
        record.grant.map { "\($0.grantId)@\(record.profile)" }
    }

    private static func cleanupParts(_ entry: String) -> (grant: String, profile: String?) {
        let parts = entry.split(separator: "@", maxSplits: 1).map(String.init)
        let profile = parts.count == 2 && ManagedNotificationValidation.profile(parts[1]) ? parts[1] : nil
        return (parts.first ?? "", profile)
    }

    static let turnOffPendingKey = "bighelp.notifications.turn-off-pending"
    static let pendingHostCleanupKey = "bighelp.notifications.pending-host-cleanup"

    /// The notification installation this phone has, if any. Setup made it; turning notifications off deletes it.
    func installationCredentials() -> BighelpManagedNotificationCredentials? { try? identity.current() }

    func credentials(for host: BighelpConfiguredHost) throws -> BighelpManagedNotificationCredentials {
        guard let credentials = try identity.current() else { throw DirectHermesError.invalidCredentials }
        try requireCurrent(host, credentials: credentials); return credentials
    }
    func requireCurrent(_ host: BighelpConfiguredHost, credentials: BighelpManagedNotificationCredentials) throws {
        try Task.checkCancellation()
        guard try identity.current() == credentials, credentials.deviceID == (try host.notificationAccountID()),
              registry.accountScope == host.accountScope,
              host.notificationScope == ManagedNotificationValidation.digest(credentials.deviceID + ":" + String(credentials.authorizationEpoch)),
              !retiredHosts.contains(host.notificationScope + ":" + host.hostConnectionID),
              registry.hosts.contains(where: { $0.id == host.id && $0.principalIdentity == host.principalIdentity
                  && $0.notificationBinding == host.notificationBinding }) else {
            throw DirectHermesError.secureStorageChanged
        }
    }
    func client(for host: BighelpConfiguredHost, profile: String) throws -> any DirectHostNotificationServing {
        try hostClient(host, profile)
    }
    func accountAPI() -> any BighelpManagedNotificationAccountAPI { api }
    func notificationContextScope() -> String {
        guard let credentials = try? identity.current() else { return "automatic-notification-identity" }
        return ManagedNotificationValidation.digest(
            [credentials.subscriberScope, credentials.deviceID, String(credentials.authorizationEpoch)].joined(separator: "\0")
        )
    }
    func refreshNotificationIdentity() async throws -> BighelpNotificationRuntimeSnapshot {
        // Never identify again while a turn-off is finishing, or while setup runs: setup identifies
        // on its own, and identifying again cancels the device registration it waits on. Tapping
        // Allow on the permission prompt brings the app back to the foreground in the middle of it.
        guard !turnOffPending, enrolling.isEmpty, let credentials = try identity.current() else {
            _ = BighelpBuzzKitRuntime.shared.configureIfPossible()
            return .current
        }
        try await providerOperation(stage: .providerIdentity) {
            try await buzzKit.identify(accountAPI: api, credentials: credentials)
        }
        try requireCurrentNotificationIdentity(credentials)
        return .current
    }
    func refreshNotificationRuntime() async throws -> BighelpNotificationRuntimeSnapshot {
        _ = try await refreshNotificationIdentity()
        guard let credentials = try identity.current() else { return .current }
        _ = try await providerOperation(stage: .providerReadiness) {
            try await buzzKit.refreshProviderReadiness(
                accountAPI: api,
                credentials: credentials,
                requiringCurrentRegistration: false
            )
        }
        try requireCurrentNotificationIdentity(credentials)
        return .current
    }
    func sendTestNotification() async throws -> BighelpNotificationTestReceipt {
        guard let credentials = try identity.current() else { throw DirectHermesError.invalidCredentials }
        let body = try ManagedNotificationValidation.data(BighelpJSONValue.object([
            "version": .integer(1), "requestId": .string(UUID().uuidString.lowercased()),
        ]))
        let response = try await api.managedNotificationRequest(
            path: Self.root + "/buzzkit/test", method: "POST", body: body, credentials: credentials
        )
        struct Envelope: Decodable { let version: Int; let test: BighelpNotificationTestReceipt }
        let result = try ManagedNotificationValidation.decode(Envelope.self, from: response)
        guard result.version == 1 else { throw DirectHermesError.invalidResponse }
        return result.test
    }
    private func list(_ credentials: BighelpManagedNotificationCredentials) async throws -> [BighelpManagedGrant] {
        try ManagedNotificationValidation.grants(await api.managedNotificationRequest(path: Self.root, method: "GET", body: nil, credentials: credentials))
    }
    private func validate(_ grant: BighelpManagedGrant, host: BighelpConfiguredHost, profile: String,
                          credentials: BighelpManagedNotificationCredentials) throws {
        try grant.validate()
        guard grant.authorizationEpoch == credentials.authorizationEpoch,
              grant.instanceId == host.hostConnectionID.lowercased(),
              grant.subscriberScope == credentials.subscriberScope,
              grant.profile == profile, grant.state != "revoked", grant.expiresAt > timestamp,
              ManagedNotificationValidation.validEnrollmentEventTypes(grant.eventTypes) else { throw DirectHermesError.invalidResponse }
    }
    private func providerOperation<Value>(
        stage: BighelpManagedNotificationSetupError.Stage,
        _ operation: @MainActor () async throws -> Value
    ) async throws -> Value {
        do {
            return try await operation()
        } catch let error as BighelpManagedNotificationSetupError {
            throw error
        } catch let error as CancellationError {
            throw error
        } catch {
            throw BighelpManagedNotificationSetupError(
                stage: stage, code: stage == .notificationPermission ? "permission_request_failed" : nil,
                underlying: BighelpNotificationErrorKind(error))
        }
    }
    private func requireCurrentNotificationIdentity(
        _ credentials: BighelpManagedNotificationCredentials
    ) throws {
        try Task.checkCancellation()
        guard try identity.current() == credentials else {
            throw DirectHermesError.secureStorageChanged
        }
    }
    private var timestamp: Int { Int(now().timeIntervalSince1970) }
    static let root = "/v1/notifications/host-grants"
}
