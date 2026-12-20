import Foundation
import os

/// The phone lease belongs to the foreground workspace, not the visibility of
/// the navigation root. Retire one lease before opening its replacement.
@MainActor
final class NativeDeviceToolLifetime {
    private var signature: String?
    private var task: Task<Void, Never>?

    func update(_ signature: String, operation: @escaping @MainActor () async -> Void) {
        guard self.signature != signature else { return }
        self.signature = signature
        let previous = task
        previous?.cancel()
        task = Task { @MainActor [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await operation()
            // A foreground check may retry a finished registration, even for the same chat.
            // A cancelled predecessor must never clear its replacement's signature.
            if !Task.isCancelled { self?.signature = nil }
        }
    }

    func stop() {
        signature = nil
        task?.cancel()
        // Retain the cancelled task until its next replacement can await the
        // authenticated close, preventing overlapping phone registrations.
    }

    deinit { task?.cancel() }
}

/// A foreground phone channel mounted on the selected Hermes plugin. The
/// native session remains Hermes-owned; this channel only handles iOS tools.
@MainActor
final class NativeDeviceToolSession {
    typealias Handler = @MainActor (DeviceToolRequest, DeviceToolScope, @escaping @MainActor () -> Bool) async -> DeviceToolResult
    private let http: any DirectHermesNativeHTTP
    private let owner: WorkspaceOwner
    private let currentOwner: @MainActor () -> WorkspaceOwner?
    private let scope: DeviceToolScope
    private let agentID: String
    private let sessionID: String
    typealias Grants = (enabled: Set<DeviceToolCapability>, askable: Set<DeviceToolCapability>)
    private let currentGrants: @MainActor () -> Grants
    private var enabled: Set<DeviceToolCapability> = []
    /// Tools that are off here but can be turned on from a card in the chat (`askFeature`). A call to one
    /// asks the person, and only a plugin that knows about cards hears of them.
    private(set) var askable: Set<DeviceToolCapability> = []
    private var renewingGrants = false
    /// Tools turned on here that this host's plugin is too old to offer.
    private(set) var needsNewerPlugin: Set<DeviceToolCapability> = []
    /// The agent the plugin serves, set when this chat is with another one and the plugin is too old to
    /// give every agent the phone's tools (`everyAgentFeature`): it refuses any other agent's channel.
    private(set) var servingAgentID: String?
    /// A plugin that shares one phone-tool hub with every agent on the host, so any agent's chat can
    /// open its channel (plugin 3.30.0).
    static let everyAgentFeature = "native-device-tools-agents-v1"
    /// A plugin that keeps a call waiting for a while when the phone is only away (a channel closed
    /// with `reason: "paused"`), instead of failing it at once.
    static let waitFeature = "native-device-tools-wait-v1"
    /// A plugin that sends a call for a tool that's off (`askable`) to the phone, which asks the person
    /// with a card, and waits for the answer.
    static let askFeature = "native-device-permission-request-v1"
    /// How long a call to an askable tool may wait: the person reads the card, then iOS asks too. Hermes
    /// waits as long for its own connect cards.
    static let askWindow = 300
    /// Every other call's longest window.
    static let callWindow = 120
    /// Why a chat's channel opened or ended, in fixed words (`DeviceTools`), for a phone whose agent
    /// can't reach its tools.
    static let log = Logger(subsystem: "app.loopdy.mobile", category: "DeviceTools")
    /// Appearance and Navigation are on by default and share nothing, so a channel with only them polls
    /// every 8 seconds: well inside the plugin's 30-second lease and tool timeout, a quarter of the
    /// traffic. An agent calls tools only while it answers, and the person who asked "show me" is
    /// waiting, so while the chat's turn runs it polls as fast as any other channel.
    var pollInterval: Duration {
        enabled.isSubset(of: [.appearance, .navigation]) && !isAnswering() ? .seconds(8) : .milliseconds(750)
    }
    private let isAnswering: @MainActor () -> Bool
    private let isAvailable: @MainActor () -> Bool
    /// True when the channel ends because bighelp went to the background, not because the chat, host
    /// or a switch changed.
    private let isPaused: @MainActor () -> Bool
    private let handle: Handler
    private let closeCleanupFactory: (@MainActor (String) -> (@MainActor () async -> Void)?)?
    private var closeCleanup: (@MainActor () async -> Void)?
    private var connectionAttempted = false
    private let channelID = UUID().uuidString.lowercased()
    private var context: DirectHermesNativeContext?
    private var cursor = 0
    private var connected = false
    private var consumed = false

    init(http: any DirectHermesNativeHTTP, owner: WorkspaceOwner,
         currentOwner: @escaping @MainActor () -> WorkspaceOwner?, scope: DeviceToolScope,
         agentID: String, sessionID: String, grants: @escaping @MainActor () -> Grants,
         isAvailable: @escaping @MainActor () -> Bool,
         isPaused: @escaping @MainActor () -> Bool = { false },
         isAnswering: @escaping @MainActor () -> Bool = { false },
         closeCleanupFactory: (@MainActor (String) -> (@MainActor () async -> Void)?)? = nil,
         handle: @escaping Handler) {
        self.http = http; self.owner = owner; self.currentOwner = currentOwner
        self.scope = scope; self.agentID = agentID; self.sessionID = sessionID
        self.currentGrants = grants
        self.isAvailable = isAvailable; self.isPaused = isPaused; self.handle = handle
        self.isAnswering = isAnswering
        self.closeCleanupFactory = closeCleanupFactory
    }

    func connect() async throws {
        try check()
        guard !consumed else { throw WorkspaceClientError.invalidRequest }
        consumed = true
        let grants = currentGrants()
        enabled = grants.enabled
        askable = grants.askable.subtracting(enabled).filter(\.sharesPersonalData)
        guard !enabled.isEmpty || !askable.isEmpty else { throw WorkspaceClientError.invalidRequest }
        let plugin = DirectHermesNativePluginClient(http: http, owner: owner, currentOwner: currentOwner)
        let context = try await plugin.loadContext()
        try check()
        guard context.features.contains("native-device-tools-v1") else {
            throw WorkspaceClientError.unavailable(.pluginRequired)
        }
        // An older plugin refuses the whole channel over a tool name it doesn't know.
        let offered = enabled.filter { $0.pluginFeature.map(context.features.contains) ?? true }
        needsNewerPlugin = enabled.subtracting(offered)
        // Likewise `askable`: only a plugin with cards takes the field, and only tools it knows.
        let asks: Set<DeviceToolCapability> = context.features.contains(Self.askFeature)
            ? askable.filter { $0.pluginFeature.map(context.features.contains) ?? true } : []
        guard !offered.isEmpty || !asks.isEmpty else { throw WorkspaceClientError.unavailable(.pluginRequired) }
        // An older plugin gives the phone's tools only to the agent it serves: another agent's chat
        // would only be refused (`profile_not_served`), and its cleanup close too, on every chat change.
        if !context.features.contains(Self.everyAgentFeature) {
            guard let served = context.servingProfileID, served == agentID else {
                servingAgentID = context.servingProfileID
                throw WorkspaceClientError.unavailable(.unsupportedOperation)
            }
        }
        enabled = offered
        askable = asks
        self.context = context
        closeCleanup = closeCleanupFactory?(channelID)
        if closeCleanup == nil, let direct = http as? DirectHermesClient,
           direct.isConnected, direct.savedConnection.workspaceAuthority == owner.authority,
           direct.savedConnection.endpoint == direct.endpoint,
           let cleanup = DirectHermesDeviceToolCloseCleanup(direct: direct, etag: context.etag, channelID: channelID) {
            closeCleanup = { [weak self] in await cleanup.close(paused: self?.closesPaused() ?? false) }
        }
        connectionAttempted = true
        var body: [String: BighelpJSONValue] = ["channelId": .string(channelID),
            "deviceId": .string(scope.deviceID), "hostId": .string(scope.hostID),
            "authorizationEpoch": .integer(scope.authorizationEpoch), "agentId": .string(agentID),
            "sessionId": .string(sessionID), "enabled": .array(enabled.map(\.rawValue).sorted().map(BighelpJSONValue.string))]
        if !askable.isEmpty { body["askable"] = .array(askable.map(\.rawValue).sorted().map(BighelpJSONValue.string)) }
        let result: [String: BighelpJSONValue]
        do {
            result = try await request("connect", body)
        } catch WorkspaceClientError.rejected(let code?, let message) where Self.refusedBeforeOpening.contains(code) {
            // The plugin opened nothing; a close would only be refused too (`channel_not_found`).
            connectionAttempted = false
            throw WorkspaceClientError.rejected(code: code, message: message)
        }
        guard result["channelId"] == .string(channelID), result["connected"] == .boolean(true) else {
            throw WorkspaceClientError.invalidResponse
        }
        connected = true
        Self.log.notice("channel open: \(self.enabled.count) on, \(self.askable.count) can ask")
    }

    func pollOnce() async throws {
        try check()
        guard connected else { throw WorkspaceClientError.transportUnavailable }
        let response = try await request("poll", ["channelId": .string(channelID), "after": .integer(cursor)])
        guard response["channelId"] == .string(channelID), let next = response["next"]?.integer,
              let rows = response["requests"]?.array, rows.count <= 8, next >= cursor else {
            throw WorkspaceClientError.invalidResponse
        }
        // Validate the complete batch before allowing any iOS execution.
        var expected = cursor
        var requestIDs: Set<String> = []
        let now = Int(Date().timeIntervalSince1970)
        var requests: [(Int, DeviceToolRequest)] = []
        for row in rows {
            guard let sequence = row.object?["sequence"]?.integer,
                  expected < Int.max, sequence == expected + 1,
                  let raw = row.object?["request"] else { throw WorkspaceClientError.invalidResponse }
            let data = try JSONEncoder().encode(raw)
            guard data.count <= 20_480 else { throw WorkspaceClientError.capacityExceeded }
            let value = try JSONDecoder().decode(DeviceToolRequest.self, from: data)
            guard value.version == 1, value.type == "device.tool.request",
                  value.sentAt > 0, value.sentAt <= now + 5,
                  value.expiresAt > now, value.expiresAt > value.sentAt,
                  !value.requestId.isEmpty, requestIDs.insert(value.requestId).inserted,
                  value.scope == scope, value.sessionId == sessionID, value.agentId == agentID,
                  let capability = value.operation.split(separator: ".").first.flatMap({ DeviceToolCapability(rawValue: String($0)) }),
                  enabled.contains(capability) || askable.contains(capability),
                  value.expiresAt - value.sentAt <= (askable.contains(capability) ? Self.askWindow : Self.callWindow)
            else { throw WorkspaceClientError.invalidResponse }
            requests.append((sequence, value)); expected = sequence
        }
        guard next == expected else { throw WorkspaceClientError.invalidResponse }
        for (sequence, value) in requests {
            try check()
            // A request can expire while an earlier one in the batch runs (a shortcut out in the
            // Shortcuts app, a big photo). Answer it as expired; closing the channel would leave
            // the chat without phone tools until something else reopened it.
            let result = value.expiresAt > Int(Date().timeIntervalSince1970)
                ? await handle(value, scope, { [self] in owns() })
                : DeviceToolResult(request: value, status: "failed", code: "request_expired",
                                   sentAt: Int(Date().timeIntervalSince1970))
            try check()
            guard result.version == 1, result.type == "device.tool.result",
                  result.requestId == value.requestId, result.deviceId == value.deviceId,
                  result.hostId == value.hostId, result.authorizationEpoch == value.authorizationEpoch,
                  result.sessionId == value.sessionId, result.agentId == value.agentId,
                  result.turnId == value.turnId, result.operation == value.operation else {
                throw WorkspaceClientError.invalidResponse
            }
            // Do not deliver data obtained before a grant/owner was retired.
            let encoded = try JSONEncoder().encode(result)
            guard encoded.count <= 256_000 else { throw WorkspaceClientError.capacityExceeded }
            let payload = try JSONDecoder().decode(BighelpJSONValue.self, from: encoded)
            do {
                let receipt = try await request("result", ["channelId": .string(channelID), "result": payload])
                guard receipt["accepted"] == .boolean(true) else { throw WorkspaceClientError.outcomeUnknown }
            } catch WorkspaceClientError.rejected(let code?, _) where Self.lateAnswerCodes.contains(code) {
                // A tool ran past its call's window (Location's precise question, fix and address can take
                // 40 seconds; the host waits 30): the host told the agent already. Only this answer is lost.
                Self.log.notice("answer not taken: \(code, privacy: .public)")
            }
            cursor = sequence
        }
    }

    func run(onConnected: @MainActor () -> Void = {}) async throws {
        do {
            try await connect()
            onConnected()
            while owns() {
                let before = cursor
                try await pollOnce()
                // Turn on keeps the original grant revision so this batch can finish. Only
                // after its receipts may the next channel advertise the newly usable tools.
                if cursor != before, !askable.isEmpty, owns(), !askable.isDisjoint(with: currentGrants().enabled) {
                    renewingGrants = true
                    break
                }
                try await waitForNextPoll()
            }
        } catch {
            Self.log.notice("channel ended: \(Self.logReason(error), privacy: .public)")
            await close()
            throw error
        }
        await close()
    }

    /// An error as fixed words: the plugin's refusal code, or the case, never a message.
    static func logReason(_ error: any Error) -> String {
        switch error {
        case WorkspaceClientError.rejected(let code, _): code ?? "rejected"
        case WorkspaceClientError.unavailable(let reason): "unavailable \(reason)"
        case let error as WorkspaceClientError: "\(error)"
        default: String(describing: type(of: error))
        }
    }

    /// Sleeps until the next poll in short slices, so a slow channel speeds up as soon as the chat's
    /// answer starts: the person who asked to be shown shouldn't wait out an 8-second nap.
    private func waitForNextPoll() async throws {
        let fast = Duration.milliseconds(750)
        var slept = Duration.zero
        while slept < pollInterval {
            if slept >= fast, isAnswering() { return }
            try await Task.sleep(for: .milliseconds(250))
            slept += .milliseconds(250)
        }
    }

    func close() async {
        guard connectionAttempted else { return }
        connectionAttempted = false
        connected = false
        if let cleanup = closeCleanup {
            closeCleanup = nil
            // An independent cleanup task survives the cancelled foreground
            // task. Its immutable authority can only close this one channel.
            await Task { @MainActor in await cleanup() }.value
            return
        }
        guard currentOwner() == owner else { return }
        var body: [String: BighelpJSONValue] = ["channelId": .string(channelID)]
        if closesPaused() { body["reason"] = .string("paused") }
        _ = try? await request("close", body, closing: true)
    }

    /// Keep undelivered calls for this phone while it renews grants or is away. An older plugin refuses fields it
    /// doesn't know, so only one with `waitFeature` hears it.
    private func closesPaused() -> Bool {
        (isPaused() || renewingGrants) && context?.features.contains(Self.waitFeature) == true
    }

    private func request(_ action: String, _ payload: [String: BighelpJSONValue], closing: Bool = false) async throws -> [String: BighelpJSONValue] {
        if !closing { try check() }
        guard currentOwner() == owner, let context else { throw WorkspaceClientError.ownerChanged }
        let guardValue = try DirectHermesNativeRequestGuard(etag: context.etag)
        let response = try await http.nativeResponse(.init(path: "/api/plugins/loopdy/native/device-tools/" + action,
            method: .post, body: payload, maximumResponseBytes: 262_144), requestGuard: guardValue)
        if !closing { try check() }
        guard currentOwner() == owner else { throw WorkspaceClientError.ownerChanged }
        let echoed = response.http.value(forHTTPHeaderField: "X-Loopdy-Request-ID") == guardValue.requestIDHeader
        let tagged = DirectHermesNativeRequestGuard.contextTag(response.http.value(forHTTPHeaderField: "ETag")) == guardValue.etag
        if !echoed || response.http.statusCode != 200 || !tagged {
            Self.log.notice("\(action, privacy: .public) answered \(response.http.statusCode) \(Self.refusalCode(response) ?? "-", privacy: .public), id \(echoed ? "echoed" : "missing", privacy: .public), tag \(tagged ? "matches" : "differs", privacy: .public)")
        }
        guard response.body.count <= 262_144, echoed else {
            throw WorkspaceClientError.invalidResponse
        }
        // The plugin's refusals carry no ETag; their code says why.
        guard response.http.statusCode == 200 else {
            throw WorkspaceClientError.rejected(code: Self.refusalCode(response))
        }
        guard tagged else {
            throw WorkspaceClientError.invalidResponse
        }
        return try response.object()
    }

    /// Runs the chat's channel, and opens a new one when the old one ends for a reason a new one fixes.
    ///
    /// The plugin says another channel holds the chat. That channel is this phone's own when its app
    /// closed before the close arrived (killed, relaunched, or the close was lost on a reconnect): an
    /// older plugin keeps it until its 30-second lease ends, so the next try waits a little longer than
    /// that. A newer plugin lets the same phone replace its own channel at once. Another device keeps
    /// the chat, so this stops after a few tries.
    ///
    /// The host no longer has the channel, or a request never reached it (`reopens(after:)`). While the
    /// chat still owns its tools, a new channel opens after each of `reopenWaits`, then the tries stop.
    /// A channel that stayed open for `steadyAfter` worked, so when it ends the waits start again.
    ///
    /// Any change to the chat or connection cancels a wait.
    static func runReopeningWhileHeld(
        attempts: Int = 4, wait: Duration = .seconds(32),
        reopenWaits: [Duration] = NativeDeviceToolSession.reopenWaits, steadyAfter: Duration = .seconds(60),
        now: @MainActor () -> ContinuousClock.Instant = { .now },
        sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        makeSession: @MainActor () -> NativeDeviceToolSession,
        onConnected: @MainActor (NativeDeviceToolSession) -> Void = { _ in },
        onWaiting: @MainActor () -> Void = {}
    ) async throws {
        var attempt = 1
        var reopened = 0
        while true {
            let session = makeSession()
            var openedAt: ContinuousClock.Instant?
            do {
                try await session.run(onConnected: { openedAt = now(); onConnected(session) })
                if session.renewingGrants, session.owns() { continue }
                return
            } catch where isChatHeld(error) && attempt < attempts {
                onWaiting()
                try await sleep(wait)
                attempt += 1
            } catch where reopens(after: error) && session.owns() {
                if let openedAt, now() - openedAt >= steadyAfter { reopened = 0 }
                guard reopened < reopenWaits.count else { throw error }
                let pause = reopenWaits[reopened]
                reopened += 1
                log.notice("channel opens again in \(pause.components.seconds) s")
                onWaiting()
                try await sleep(pause)
                guard session.owns() else { throw error }
            }
        }
    }

    /// The waits before each new channel after the host ended one. The first is short: for two minutes
    /// the plugin keeps a call that finds no channel waiting for the phone that had one
    /// (`LAPSE_MEMORY_SECONDS`), and a call waits 30 seconds at most. The last ends about a minute
    /// later, well inside those two, and a host that is down gets six requests, never a stream.
    static let reopenWaits: [Duration] = [1, 2, 4, 8, 16, 32].map { .seconds($0) }

    /// Refusals that say the plugin no longer has this channel, or its context moved on. `phone_unavailable`
    /// is one it retired: its lease ran out while a slow tool ran, the same phone replaced it, or Hermes
    /// unloaded the agent's plugin. `channel_not_found` is one it never had: it started again.
    /// `session_not_found`: a new chat may not yet be visible to the plugin's session lookup.
    static let reopenCodes: Set<String> = [
        "phone_unavailable", "channel_not_found", "channel_owner_changed", "context_changed", "feed_gap",
        "device_tools_unavailable", "session_not_found",
    ]

    /// Whether a new channel can fix why this one ended: the host no longer has it, or a request never
    /// got there (a lost connection, a time-out).
    static func reopens(after error: any Error) -> Bool {
        switch error {
        case WorkspaceClientError.rejected(let code?, _): reopenCodes.contains(code)
        case WorkspaceClientError.transportUnavailable: true
        case DirectHermesError.connectionFailed, DirectHermesError.notConnected,
             DirectHermesError.timedOut(_), DirectHermesError.disconnected(_): true
        default: false
        }
    }

    /// Refusals of one answer the host stopped waiting for (the call's deadline passed, or its turn
    /// ended). The channel is fine.
    private static let lateAnswerCodes: Set<String> = ["result_replay", "result_unknown", "result_expired"]

    /// The plugin's code when another channel holds this chat.
    static let chatHeldCode = "channel_ambiguous"

    static func isChatHeld(_ error: any Error) -> Bool {
        guard case WorkspaceClientError.rejected(let code, _) = error else { return false }
        return code == chatHeldCode
    }

    /// Connect refusals that leave no channel on the host, so there is nothing to close.
    private static let refusedBeforeOpening: Set<String> = [
        chatHeldCode, "profile_not_served", "profile_not_found", "session_not_found", "channel_capacity",
        "channel_id_consumed",
    ]

    /// The plugin's own reason for a refusal: a short code, or nil.
    private static func refusalCode(_ response: DirectHermesHTTP.Response) -> String? {
        guard let code = (try? response.object())?["error"]?.object?["code"]?.string,
              (1...64).contains(code.utf8.count),
              code.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }) else {
            return nil
        }
        return code
    }

    /// Whether the chat still owns this channel's tools: the same owner, still available, not cancelled.
    func owns() -> Bool { currentOwner() == owner && isAvailable() && !Task.isCancelled }
    private func check() throws { guard owns() else { throw WorkspaceClientError.ownerChanged } }
}

/// What Settings › Device access says about the phone's channel. Appearance is on for everyone, so on
/// its own it never asks the person to open a chat or check the plugin; it only says when the plugin
/// is too old to offer it.
enum DeviceToolChannelNote {
    static func noChat(enabled: Set<DeviceToolCapability>) -> String? {
        enabled.contains(where: \.sharesPersonalData) ? "Open a chat to use this iPhone’s shared data." : nil
    }

    /// Another agent's chat is open; only the agent the plugin serves can use the phone's tools.
    static func otherAgent(enabled: Set<DeviceToolCapability>, servingAgentName: String) -> String? {
        enabled.contains(where: \.sharesPersonalData)
            ? "Open a chat with \(servingAgentName) to use this iPhone’s shared data." : nil
    }

    /// The chat's channel waits for an earlier one to end, or for a new one after the host ended the last
    /// (`NativeDeviceToolSession.runReopeningWhileHeld`).
    static func reconnecting(enabled: Set<DeviceToolCapability>) -> String? {
        enabled.contains(where: \.sharesPersonalData) ? "Device access connects again in a moment." : nil
    }

    /// Another device keeps this chat's channel: one chat uses one device's data at a time.
    static func heldElsewhere(enabled: Set<DeviceToolCapability>) -> String? {
        enabled.contains(where: \.sharesPersonalData)
            ? "Another device uses this chat’s shared data. Close the chat there, then open it again here." : nil
    }

    static func connected(needsNewerPlugin: Set<DeviceToolCapability>) -> String? {
        let others = DeviceToolCapability.allCases.filter {
            needsNewerPlugin.contains($0) && $0 != .location && $0.sharesPersonalData
        }
        let wants = [
            needsNewerPlugin.contains(.location) ? "share your location" : nil,
            others.isEmpty ? nil : "use \(ListFormatter.localizedString(byJoining: others.map(\.title)))",
            needsNewerPlugin.contains(.appearance) ? "let bots change how Bighelp looks" : nil,
            needsNewerPlugin.contains(.navigation) ? "let bots show you around Bighelp" : nil,
        ].compactMap { $0 }
        guard !wants.isEmpty else { return nil }
        return "To \(wants.joined(separator: " and ")), update the Bighelp plugin on this computer."
    }

    static func failed(enabled: Set<DeviceToolCapability>, needsNewerPlugin: Set<DeviceToolCapability>) -> String? {
        if !needsNewerPlugin.isEmpty, needsNewerPlugin == enabled { return connected(needsNewerPlugin: needsNewerPlugin) }
        guard enabled.contains(where: \.sharesPersonalData) else { return nil }
        return "Device access is not connected. Check the Bighelp plugin on this computer, then reopen the chat."
    }
}

/// One fixed-route cleanup prepared before allocating a phone channel. It
/// cannot refresh credentials, reconnect, or access a newly selected host.
@MainActor
private final class DirectHermesDeviceToolCloseCleanup {
    private let endpoint: DirectHermesEndpoint
    private let bearer: String?
    private let sessionToken: String?
    private let guardValue: DirectHermesNativeRequestGuard
    private let channelID: String
    private var consumed = false

    init?(direct: DirectHermesClient, etag: String, channelID: String) {
        guard UUID(uuidString: channelID) != nil,
              let guardValue = try? DirectHermesNativeRequestGuard(etag: etag) else { return nil }
        let saved = direct.savedConnection
        switch saved.authentication {
        case .bearer(let token, _, _):
            guard (try? DirectHermesSecretValidation.validate(token)) != nil else { return nil }
            bearer = token; sessionToken = nil
        case .dashboardSession(let token, _), .legacyLoopbackToken(let token):
            guard (try? DirectHermesSecretValidation.validate(token)) != nil else { return nil }
            bearer = nil; sessionToken = token
        }
        endpoint = direct.endpoint
        self.guardValue = guardValue; self.channelID = channelID
    }

    func close(paused: Bool) async {
        guard !consumed else { return }
        consumed = true
        let http = DirectHermesHTTP(endpoint: endpoint)
        defer { http.invalidate() }
        var body: [String: BighelpJSONValue] = ["channelId": .string(channelID)]
        if paused { body["reason"] = .string("paused") }
        _ = try? await http.send(route: "/api/plugins/loopdy/native/device-tools/close", method: "POST",
            body: body, bearer: bearer, legacyToken: sessionToken,
            maximumResponseBytes: 16_384, nativeGuard: guardValue)
    }
}
