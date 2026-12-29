import Foundation

struct DirectHermesNativeRequestGuard: Equatable, Sendable {
    let etag: String
    let requestID: UUID
    var requestIDHeader: String { requestID.uuidString.lowercased() }

    init(etag: String, requestID: UUID = UUID()) throws {
        guard Self.validETag(etag) else { throw WorkspaceClientError.invalidResponse }
        self.etag = etag
        self.requestID = requestID
    }

    /// The plugin context a reply's ETag names. A proxy that compresses the reply
    /// changes the tag: a Cloudflare Tunnel marks it weak (`W/`, for every iPhone, which
    /// always accepts compression) and Caddy's `encode` adds the coding inside the quotes
    /// (`"sha256:…-gzip"`). The tag under either is the same context.
    static func contextTag(_ header: String?) -> String? {
        guard var value = header else { return nil }
        if value.hasPrefix("W/") { value.removeFirst(2) }
        if let coding = ["gzip", "zstd", "br", "deflate"].first(where: { value.hasSuffix("-\($0)\"") }) {
            value = String(value.dropLast(coding.utf8.count + 2)) + "\""
        }
        return validETag(value) ? value : nil
    }

    static func validETag(_ value: String) -> Bool {
        guard value.utf8.count == 73, value.hasPrefix("\"sha256:"), value.hasSuffix("\"") else { return false }
        return value.dropFirst(8).dropLast().utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}

struct DirectHermesNativeContext: Equatable, Sendable {
    let owner: WorkspaceOwner
    let pluginVersion: String
    let runtimeID: String
    let servingProfileID: String?
    let providerID: String?
    let userID: String?
    let displayName: String?
    let features: Set<String>
    /// Features this computer can't offer, with the plugin's fixed reason code
    /// (`{"native-workflows-v1": "chat_runner_missing"}`), so screens can say why.
    let unavailable: [String: String]
    let etag: String

    /// Plugins list at most 64 features to releases before this one, which refuse more
    /// (`DirectHermesHTTP.featureListHeader`); this one asks for all of them.
    static let maximumFeatures = 256

    init(response: DirectHermesHTTP.Response, owner: WorkspaceOwner, openClaw: Bool = false) throws {
        guard response.http.statusCode == 200, response.body.count <= 16_384,
              owner.authority.kind == .direct,
              let etag = DirectHermesNativeRequestGuard.contextTag(response.http.value(forHTTPHeaderField: "ETag")),
              response.http.value(forHTTPHeaderField: "Cache-Control")?.lowercased().contains("no-store") == true else {
            throw WorkspaceClientError.invalidResponse
        }
        let value = try response.object()
        guard value["schemaVersion"]?.integer == 1,
              let version = value["pluginVersion"]?.string,
              let runtime = value["runtimeId"]?.string,
              let values = value["features"]?.array, values.count <= Self.maximumFeatures else {
            throw WorkspaceClientError.invalidResponse
        }
        let principal: [String: BighelpJSONValue]
        let provider: String?
        let user: String?
        if openClaw {
            guard owner.authority.providerID == "openclaw", value["principal"] == .null else {
                throw WorkspaceClientError.invalidResponse
            }
            principal = [:]; provider = nil; user = nil
        } else if owner.authority.providerID == nil {
            guard owner.authority.principalID == "dashboard-session", value["principal"] == .null else {
                throw WorkspaceClientError.invalidResponse
            }
            principal = [:]; provider = nil; user = nil
        } else {
            guard let identity = value["principal"]?.object,
                  let p = identity["provider"]?.string, let u = identity["userId"]?.string,
                  DirectHermesIdentity.matches(p, owner.authority.providerID),
                  DirectHermesIdentity.matches(u, owner.authority.principalID) else {
                throw WorkspaceClientError.invalidResponse
            }
            principal = identity; provider = p; user = u
        }
        try WorkspaceAuthority.validateIdentifier(version, maximumBytes: 128)
        try WorkspaceAuthority.validateIdentifier(runtime, maximumBytes: 256)
        let features = try Set(values.map { value in
            guard let text = value.string else { throw WorkspaceClientError.invalidResponse }
            try WorkspaceAuthority.validateIdentifier(text, maximumBytes: 128)
            return text
        })
        guard features.contains("native-context-v1"), features.count == values.count else {
            throw WorkspaceClientError.invalidResponse
        }
        let profile: String?
        switch value["servingProfileId"] {
        case .null?: profile = nil
        case .string(let value)?:
            try WorkspaceAuthority.validateIdentifier(value, maximumBytes: 128)
            guard features.contains("serving-profile-v1") else { throw WorkspaceClientError.invalidResponse }
            profile = value
        default: throw WorkspaceClientError.invalidResponse
        }
        let display: String?
        switch principal["displayName"] {
        case nil, .null?: display = nil
        case .string(let value)?:
            guard value.utf8.count <= 200 else { throw WorkspaceClientError.invalidResponse }
            display = value
        default: throw WorkspaceClientError.invalidResponse
        }
        self.owner = owner
        pluginVersion = version
        runtimeID = runtime
        servingProfileID = profile
        providerID = provider
        userID = user
        displayName = display
        self.features = features
        unavailable = Self.unavailable(value["unavailable"])
        self.etag = etag
    }

    /// Lenient: a bad entry is left out, never failing the whole context.
    private static func unavailable(_ value: BighelpJSONValue?) -> [String: String] {
        guard let object = value?.object, object.count <= 64 else { return [:] }
        var result: [String: String] = [:]
        for (feature, reason) in object {
            guard let code = reason.string, !code.isEmpty, code.utf8.count <= 64,
                  (try? WorkspaceAuthority.validateIdentifier(feature, maximumBytes: 128)) != nil,
                  (try? WorkspaceAuthority.validateIdentifier(code, maximumBytes: 64)) != nil else { continue }
            result[feature] = code
        }
        return result
    }

    /// Why an OpenClaw computer's bots have none of the plugin's tools, and the step that gives them. The
    /// plugin's own pages work without them, so nothing else shows it: a bot asked for a card just answers in
    /// text. Nil when the tools are on, on Hermes, and for a plugin too old to say.
    var openClawToolsNote: String? {
        let feature = "bighelp-openclaw-tools-v1"
        guard owner.authority.providerID == "openclaw", !features.contains(feature),
              let reason = unavailable[feature] else { return nil }
        let missing = String(localized: "The Bighelp plugin is on, but its tools are off, so bots can't show cards or use this device.")
        guard reason == "tools_not_allowed" else { return missing }
        return missing + " " + String(localized: "On the computer, add \"bighelp\" to tools.alsoAllow in openclaw.json and restart the Gateway.")
    }

    var projection: [String: BighelpJSONValue] {
        [
            "schemaVersion": .integer(1), "pluginVersion": .string(pluginVersion),
            "runtimeId": .string(runtimeID), "servingProfileId": servingProfileID.map(BighelpJSONValue.string) ?? .null,
            "principal": providerID.map { provider in .object([
                "provider": .string(provider), "userId": userID.map(BighelpJSONValue.string) ?? .null,
                "displayName": displayName.map(BighelpJSONValue.string) ?? .null,
            ]) } ?? .null,
            "features": .array(features.sorted().map(BighelpJSONValue.string)),
        ]
        .merging(unavailable.isEmpty ? [:] : ["unavailable": .object(unavailable.mapValues(BighelpJSONValue.string))]) { $1 }
    }
}

@MainActor
protocol DirectHermesNativeHTTP: AnyObject {
    func nativeResponse(_ request: DirectHermesHTTPRequest,
                        requestGuard: DirectHermesNativeRequestGuard?) async throws -> DirectHermesHTTP.Response
}

@MainActor
final class DirectHermesNativePluginClient {
    private let http: any DirectHermesNativeHTTP
    private let owner: WorkspaceOwner
    private let currentOwner: @MainActor () -> WorkspaceOwner?
    private(set) var context: DirectHermesNativeContext?

    init(http: any DirectHermesNativeHTTP, owner: WorkspaceOwner,
         currentOwner: @escaping @MainActor () -> WorkspaceOwner?) {
        self.http = http
        self.owner = owner
        self.currentOwner = currentOwner
    }

    /// Snapshot the active Direct authority while the workspace still owns it.
    /// The resulting handle is restricted to one close request and does not use
    /// this client's mutable authenticator after the owner is retired.
    func makeNativeVoiceCloseCleanup(agentID: String, sessionID: String,
                                     voiceID: String) -> DirectHermesVoiceCloseCleanup? {
        guard currentOwner() == owner,
              let context, context.owner == owner,
              let direct = http as? DirectHermesClient, direct.isConnected else { return nil }
        let saved = direct.savedConnection
        guard saved.endpoint == direct.endpoint, saved.workspaceAuthority == owner.authority else { return nil }
        return DirectHermesVoiceCloseCleanup(
            endpoint: direct.endpoint,
            authentication: saved.authentication,
            owner: owner,
            nativeContextETag: context.etag,
            agentID: agentID,
            sessionID: sessionID,
            voiceID: voiceID
        )
    }

    func loadContext(force: Bool = false) async throws -> DirectHermesNativeContext {
        try check()
        if !force, let context { return context }
        let response = try await http.nativeResponse(
            .init(path: "/api/plugins/loopdy/native/context", method: .get, maximumResponseBytes: 16_384),
            requestGuard: nil
        )
        try check()
        guard response.http.statusCode == 200 else {
            context = nil
            throw responseError(response, mutation: false)
        }
        let value = try DirectHermesNativeContext(response: response, owner: owner,
            openClaw: (http as? DirectHermesClient)?.savedConnection.isOpenClaw == true)
        context = value
        return value
    }

    func perform(_ operation: WorkspaceOperation, payload: [String: BighelpJSONValue]) async throws -> [String: BighelpJSONValue] {
        try check()
        if operation == .nativeContext {
            guard payload.isEmpty else { throw WorkspaceClientError.invalidRequest }
            return try await loadContext(force: true).projection
        }
        let route = try Self.route(operation)
        let requestLimit = route.maximumRequestBytes
            ?? (Self.smallRequestFeatures.contains(route.feature) ? 196_608 : 1_048_576)
        try DirectHermesWire.validateValueSize(.object(payload), limit: requestLimit)
        guard try JSONEncoder().encode(BighelpJSONValue.object(payload)).count <= requestLimit else {
            throw WorkspaceClientError.capacityExceeded
        }
        let context = try await loadContext()
        guard context.features.contains(route.feature) else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        let requestGuard = try DirectHermesNativeRequestGuard(etag: context.etag)
        let request = DirectHermesHTTPRequest(
            path: "/api/plugins/loopdy/native/" + route.path, method: route.method, body: payload,
            maximumResponseBytes: route.maximumResponseBytes, timeout: route.timeout
        )
        let response: DirectHermesHTTP.Response
        do {
            try check()
            response = try await http.nativeResponse(request, requestGuard: requestGuard)
            try check()
        } catch {
            try check()
            if route.isMutation { throw WorkspaceClientError.outcomeUnknown }
            throw error
        }
        let echoedID = response.http.value(forHTTPHeaderField: "X-Loopdy-Request-ID")
        if let echoedID, echoedID != requestGuard.requestIDHeader {
            throw route.isMutation ? WorkspaceClientError.outcomeUnknown : WorkspaceClientError.invalidResponse
        }
        guard (200...299).contains(response.http.statusCode) else {
            if [401, 403, 412, 428].contains(response.http.statusCode) { self.context = nil }
            throw responseError(response, mutation: route.isMutation, knownOutcomeCodes: route.knownOutcomeCodes)
        }
        guard echoedID == requestGuard.requestIDHeader,
              DirectHermesNativeRequestGuard.contextTag(response.http.value(forHTTPHeaderField: "ETag")) == requestGuard.etag else {
            self.context = nil
            throw route.isMutation ? WorkspaceClientError.outcomeUnknown : WorkspaceClientError.invalidResponse
        }
        do { return try response.object() }
        catch { throw route.isMutation ? WorkspaceClientError.outcomeUnknown : WorkspaceClientError.invalidResponse }
    }

    /// Plugins from 2.16.1 can restart the Hermes process that serves them.
    static let hostRestartFeature = "native-host-restart-v1"

    /// Asks the plugin to restart the Hermes process serving this connection in
    /// place, so an updated plugin loads. The connection drops right after.
    func restartHost() async throws {
        let context = try await loadContext(force: true)
        guard context.features.contains(Self.hostRestartFeature) else {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        let requestGuard = try DirectHermesNativeRequestGuard(etag: context.etag)
        let response = try await http.nativeResponse(.init(
            path: "/api/plugins/loopdy/native/host/restart", method: .post,
            body: ["confirm": .boolean(true)], maximumResponseBytes: 16_384
        ), requestGuard: requestGuard)
        try check()
        guard (200...299).contains(response.http.statusCode),
              try response.object()["restarting"]?.boolean == true else {
            throw responseError(response, mutation: true)
        }
    }

    /// Features whose plugin routes refuse requests over 192 KB.
    private static let smallRequestFeatures: Set<String> = ["native-card-templates-v1", workflowsFeature,
                                                            workflowsEditFeature, workflowsTriggerFeature,
                                                            MyTemplatesWire.feature, ImageDraftWire.feature,
                                                            SpacesWire.feature]

    /// Workflows: stages run by agents on the host, with your sign-off.
    static let workflowsFeature = "native-workflows-v1"
    /// Workflows editing: connections and places on the canvas, your templates, pins and unarchive.
    static let workflowsEditFeature = "native-workflows-edit-v1"
    /// Workflow triggers: manual, or a schedule the computer runs as a cron job.
    static let workflowsTriggerFeature = "native-workflows-trigger-v1"

    static func supports(_ operation: WorkspaceOperation) -> Bool {
        operation == .nativeContext || (try? route(operation)) != nil
    }

    /// A route's full path and the largest answer it allows, for checking it against the HTTP
    /// client's own size fence (`DirectHermesHTTP.responseLimit`).
    static func responseBudget(_ operation: WorkspaceOperation) -> (path: String, maximumResponseBytes: Int)? {
        guard let route = try? route(operation) else { return nil }
        return ("/api/plugins/loopdy/native/" + route.path, route.maximumResponseBytes)
    }

    private struct Route {
        let path: String
        let feature: String
        let isMutation: Bool
        var maximumResponseBytes = DirectHermesWire.maximumMessageBytes
        var timeout: TimeInterval = 20
        var method: DirectHermesHTTPRequest.Method = .post
        /// A route that takes file bytes; others keep the 1 MiB (or 192 KiB) request cap.
        /// `DirectHermesHTTP.requestBodyLimit` must allow the same.
        var maximumRequestBytes: Int?
        /// 5xx codes this route's plugin sends only once it knows what happened, so they read as a
        /// refusal (`.rejected`) rather than an unknown outcome.
        var knownOutcomeCodes: Set<String> = []
    }

    private static func route(_ operation: WorkspaceOperation) throws -> Route {
        switch operation {
        case .nativeVoiceStatus, .nativeVoiceOffer, .nativeVoicePoll, .nativeVoiceResult, .nativeVoiceClose:
            return Route(path: "voice/" + operation.rawValue.replacingOccurrences(of: "native.voice.", with: ""),
                         feature: "native-voice-v1", isMutation: ![.nativeVoiceStatus, .nativeVoicePoll].contains(operation),
                         maximumResponseBytes: 196_608)
        case .nativeVoiceGeminiStatus:
            return Route(path: "voice/status", feature: "native-voice-gemini-v1", isMutation: false,
                         maximumResponseBytes: 196_608)
        case .nativeVoiceGeminiOffer:
            return Route(path: "voice/offer", feature: "native-voice-gemini-v1", isMutation: true,
                         maximumResponseBytes: 196_608)
        case .nativeVoiceTranscript:
            return Route(path: "voice/transcript", feature: LiveVoiceSpokenTurns.feature, isMutation: true,
                         maximumResponseBytes: 65_536)
        case .projectsGitCapabilities:
            return Route(path: "projects/git/capabilities", feature: "native-project-git-read-v1",
                         isMutation: false, maximumResponseBytes: 196_608)
        case .projectsGitStatus:
            return Route(path: "projects/git/status", feature: "native-project-git-read-v1",
                         isMutation: false, maximumResponseBytes: 196_608)
        case .projectsGitDiff:
            return Route(path: "projects/git/diff", feature: "native-project-git-read-v1",
                         isMutation: false, maximumResponseBytes: 196_608)
        case .cardsTemplatesList:
            return Route(path: "cards/templates/list", feature: "native-card-templates-v1", isMutation: false, maximumResponseBytes: 196_608)
        case .cardsTemplatesInstall:
            return Route(path: "cards/templates/install", feature: "native-card-templates-v1", isMutation: true, maximumResponseBytes: 196_608)
        case .cardsTemplatesRemove:
            return Route(path: "cards/templates/remove", feature: "native-card-templates-v1", isMutation: true, maximumResponseBytes: 196_608)
        case .wikiRoots: return Route(path: "wiki/roots", feature: "native-wiki-v1", isMutation: false)
        case .wikiConnect: return Route(path: "wiki/connect", feature: "native-wiki-v1", isMutation: true)
        case .wikiResolve: return Route(path: "wiki/resolve", feature: "native-wiki-v1", isMutation: false)
        case .wikiList: return Route(path: "wiki/list", feature: "native-wiki-v1", isMutation: false)
        case .wikiRead: return Route(path: "wiki/read", feature: "native-wiki-v1", isMutation: false)
        case .wikiSearch: return Route(path: "wiki/search", feature: "native-wiki-v1", isMutation: false)
        case .wikiImage: return Route(path: "wiki/image", feature: "native-wiki-v1", isMutation: false)
        case .wikiSaveBegin: return Route(path: "wiki/save/begin", feature: "native-wiki-v1", isMutation: true)
        case .wikiSaveChunk: return Route(path: "wiki/save/chunk", feature: "native-wiki-v1", isMutation: true)
        case .wikiSaveCommit: return Route(path: "wiki/save/commit", feature: "native-wiki-v1", isMutation: true)
        case .wikiSaveStatus: return Route(path: "wiki/save/status", feature: "native-wiki-v1", isMutation: false)
        case .wikiDisconnect: return Route(path: "wiki/disconnect", feature: "native-wiki-disconnect-v1", isMutation: true)
        // A big file takes the host a while to copy in, and a 4 MB piece takes
        // a slow phone link longer than an ordinary request.
        case .attachmentsResolve:
            return Route(path: "attachments/resolve", feature: "native-agent-attachments-v1",
                         isMutation: false, maximumResponseBytes: 1_048_576, timeout: 60)
        case .attachmentsFetch:
            return Route(path: "attachments/fetch", feature: "native-agent-attachments-v1",
                         isMutation: false, maximumResponseBytes: 4 * 1_024 * 1_024 + 65_536, timeout: 60)
        case .groupActivityOpen:
            return Route(path: "groups/activity/open", feature: "native-room-activity-v1", isMutation: true, maximumResponseBytes: 196_608)
        case .groupActivityPoll:
            return Route(path: "groups/activity/poll", feature: "native-room-activity-v1", isMutation: false, maximumResponseBytes: 196_608)
        case .groupActivityClose:
            return Route(path: "groups/activity/close", feature: "native-room-activity-v1", isMutation: true, maximumResponseBytes: 196_608)
        case .attachmentsBoard:
            // The host copies the file in before it answers, as for a chat file.
            return Route(path: "attachments/board", feature: "native-agent-board-files-v1",
                         isMutation: false, maximumResponseBytes: 16_384, timeout: 60)
        case .attachmentsRecent:
            return Route(path: "attachments/recent", feature: "native-agent-media-v1", isMutation: false,
                         maximumResponseBytes: 196_608)
        case .boardList:
            return Route(path: "board/list", feature: "native-agent-board-v1", isMutation: false,
                         maximumResponseBytes: 2 * 1_024 * 1_024)
        case .boardUpdate:
            return Route(path: "board/update", feature: "native-agent-board-v1", isMutation: true,
                         maximumResponseBytes: 196_608)
        case .boardMedia:
            return Route(path: "board/media", feature: "native-agent-board-v1", isMutation: false,
                         maximumResponseBytes: 12 * 1_024 * 1_024)
        case .boardActivity:
            return Route(path: "board/activity", feature: "native-agent-board-v1", isMutation: false,
                         maximumResponseBytes: 2 * 1_024 * 1_024)
        case .boardApprovals:
            return Route(path: "board/approvals", feature: "native-agent-board-v1", isMutation: false,
                         maximumResponseBytes: 2 * 1_024 * 1_024)
        case .usageList:
            // The host asks every provider before answering: finding them, then up to 20 seconds.
            return Route(path: "usage/list", feature: "native-provider-usage-v1", isMutation: false,
                         maximumResponseBytes: 196_608, timeout: 60)
        case .usageActivity:
            // Reads the agent's own sessions; a 90-day range of a busy agent is a few thousand rows.
            return Route(path: "usage/activity", feature: "native-usage-activity-v1", isMutation: false,
                         maximumResponseBytes: 1_048_576, timeout: 30)
        case .composioStatus:
            return Route(path: "composio/status", feature: "native-composio-v1", isMutation: false,
                         maximumResponseBytes: 32_768)
        case .composioInstall:
            return Route(path: "composio/install", feature: "native-composio-v1", isMutation: true,
                         maximumResponseBytes: 32_768)
        case .agentTalkRuns:
            // Read every few seconds while an agent waits on another; small and quick.
            return Route(path: "agents/talk", feature: DirectHermesAgentTalkReader.feature, isMutation: false,
                         maximumResponseBytes: 65_536, timeout: 10)
        case .chatActivity:
            // Read every few seconds while a chat is open; tiny.
            return Route(path: "chat/activity", feature: DirectHermesAgentTalkReader.chatActivityFeature,
                         isMutation: false, maximumResponseBytes: 4_096, timeout: 10)
        case .chatStop:
            return Route(path: "chat/stop", feature: DirectHermesAgentTalkReader.chatActivityFeature,
                         isMutation: true, maximumResponseBytes: 4_096, timeout: 10)
        case .chatLive:
            // Waits up to 10 seconds for new frames; an answer holds a turn's text and tool output.
            return Route(path: "chat/live", feature: DirectHermesAgentTalkReader.chatLiveFeature, isMutation: false,
                         maximumResponseBytes: 2_097_152, timeout: 30)
        case .agentDeliveries:
            // Read every few seconds while a message to another agent is out; replies are at most 32,000 characters.
            return Route(path: "agents/deliveries", feature: DirectHermesAgentTalkReader.deliveriesFeature,
                         isMutation: false, maximumResponseBytes: 1_048_576, timeout: 10)
        case .agentsActivity:
            // Read every few seconds while the Bots view shows; at most 64 agents.
            return Route(path: "agents/activity", feature: DirectHermesBotChatActivityClient.feature,
                         isMutation: false, maximumResponseBytes: 32_768, timeout: 10)
        case .computerScreenStatus, .computerScreenObserve:
            // Read when the Computer tab shows, and once for each viewer connection.
            return Route(path: operation.rawValue.replacingOccurrences(of: ".", with: "/"),
                         feature: LiveComputerScreenService.feature, isMutation: false,
                         maximumResponseBytes: 4_096, timeout: 10)
        case .agentsToday:
            // Read while a bot's Dashboard shows; at most 200 short rows (the plugin caps the answer at 512 KB).
            return Route(path: "agents/today", feature: AgentTodayItem.feature,
                         isMutation: false, maximumResponseBytes: 524_288, timeout: 15)
        case .agentsTodayDetail:
            // Read while one item's read-out shows; the plugin caps the answer at 512 KB.
            return Route(path: "agents/today/detail", feature: AgentTodayDetail.feature,
                         isMutation: false, maximumResponseBytes: 524_288, timeout: 15)
        case .coreFilesList, .coreFilesRead, .coreFilesWrite:
            // A file is at most 512 KB, sent whole.
            return Route(path: operation.rawValue.replacingOccurrences(of: ".", with: "/"),
                         feature: DirectHermesCoreFilesClient.feature, isMutation: operation == .coreFilesWrite,
                         maximumResponseBytes: 1_310_720, timeout: 30)
        case .marketplacePlugins:
            // About 100 KB for 1,000 plugins. The first read of a day waits on the marketplace feed.
            return Route(path: "marketplace/plugins", feature: DirectHermesPluginMarketplaceClient.feature,
                         isMutation: false, maximumResponseBytes: 1_048_576, timeout: 30)
        case .botChatCreate:
            // Hermes may start the agent's own gateway first.
            return Route(path: "bot-chat/create", feature: "native-bot-chat-v1", isMutation: true,
                         maximumResponseBytes: 16_384, timeout: 60)
        case .uploadsStart, .uploadsStatus, .uploadsDiscard:
            return Route(path: operation.rawValue.replacingOccurrences(of: ".", with: "/"),
                         feature: BigFileUploads.feature, isMutation: operation != .uploadsStatus,
                         maximumResponseBytes: 16_384, timeout: 30)
        case .uploadsFinish:
            // The host reads the whole file back to check it before it answers.
            return Route(path: "uploads/finish", feature: BigFileUploads.feature, isMutation: true,
                         maximumResponseBytes: 16_384, timeout: 60)
        case .voiceCatalog:
            return Route(path: "voice-catalog", feature: "native-voice-catalog-v1", isMutation: false,
                         maximumResponseBytes: 131_072, timeout: 20)
        case .teamSettings:
            // Turning it on saves each agent's config on the computer.
            return Route(path: "team", feature: DirectHermesTeamworkClient.feature, isMutation: true,
                         maximumResponseBytes: 65_536, timeout: 30)
        case .myTemplatesList:
            // Up to 40 templates of up to 20,000 characters each.
            return Route(path: "my-templates/list", feature: MyTemplatesWire.feature, isMutation: false,
                         maximumResponseBytes: 4 * 1_024 * 1_024)
        case .myTemplatesSave:
            return Route(path: "my-templates/save", feature: MyTemplatesWire.feature, isMutation: true,
                         maximumResponseBytes: 196_608)
        case .myTemplatesDelete:
            return Route(path: "my-templates/delete", feature: MyTemplatesWire.feature, isMutation: true,
                         maximumResponseBytes: 16_384)
        case .appStateRead, .appStateWrite:
            // Two keys of at most 64 KB each; a person's whole file is at most 512 KB.
            return Route(path: operation.rawValue.replacingOccurrences(of: ".", with: "/"),
                         feature: AppStateWire.feature, isMutation: operation == .appStateWrite,
                         maximumResponseBytes: 589_824, timeout: 20)
        case .vaultLink:
            return Route(path: "vault/link", feature: CredentialVault.linkFeature, isMutation: true,
                         maximumResponseBytes: 65_536)
        case .skillsImport:
            // Up to 3 MB of zipped skill folder, base64 in JSON; the host checks and scans each file.
            return Route(path: "skills/import", feature: DirectHermesSkillsAndToolsClient.importFeature, isMutation: true,
                         maximumResponseBytes: 65_536, timeout: 60,
                         maximumRequestBytes: DirectHermesSkillsAndToolsClient.maximumUploadRequestBytes)
        case .telemetrySet:
            // The switch for the host's own usage reports; `{"enabled": bool}`, answered the same as a read.
            return Route(path: "telemetry", feature: WorkspaceTelemetryHostEndpoint.feature, isMutation: true,
                         maximumResponseBytes: 16_384, timeout: 10, method: .put)
        case .imageActionsGet:
            return Route(path: "image-actions/get", feature: ImageDraftWire.feature, isMutation: false,
                         maximumResponseBytes: 65_536)
        case .imageActionsSave:
            return Route(path: "image-actions/save", feature: ImageDraftWire.feature, isMutation: true,
                         maximumResponseBytes: 65_536)
        case .imageDraftsStates:
            // Read every few seconds while a chat shows drafts; at most 50 a call.
            return Route(path: "image-drafts/states", feature: ImageDraftWire.feature, isMutation: false,
                         maximumResponseBytes: 65_536, timeout: 10)
        case .imageDraftsSource:
            // About 3 MB of picture a piece, base64 in JSON.
            return Route(path: "image-drafts/source", feature: ImageDraftWire.feature, isMutation: false,
                         maximumResponseBytes: 4 * 1_024 * 1_024 + 65_536, timeout: 60)
        case .imageDraftsClaim, .imageDraftsFinish, .imageDraftsDiscard, .imageDraftsReopen:
            // image-drafts.claim -> image-drafts/claim
            return Route(path: operation.rawValue.replacingOccurrences(of: ".", with: "/"),
                         feature: ImageDraftWire.feature, isMutation: true, maximumResponseBytes: 16_384)
        case .htmlAppsGet:
            // A page in pieces of up to 2 MiB, base64 in JSON: every piece fits the usual answer cap.
            return Route(path: "html-apps/get", feature: HTMLAppWire.feature, isMutation: false, timeout: 60)
        case .htmlAppsData:
            // Read every few seconds while a live app is open; at most 1 MiB of data.
            return Route(path: "html-apps/data", feature: HTMLAppWire.feature, isMutation: false,
                         maximumResponseBytes: 2 * 1_024 * 1_024 + 131_072, timeout: 10)
        case .browserPreviewsLive, .browserPreviewsPicture:
            // browser-previews.live -> browser-previews/live. One small picture, base64 in JSON.
            return Route(path: operation.rawValue.replacingOccurrences(of: ".", with: "/"),
                         feature: BrowserPreviewWire.feature, isMutation: false, maximumResponseBytes: 524_288, timeout: 10)
        case .spacesList:
            // Every bot's live spaces; cards the phone has are left out, and the plugin keeps the rest
            // under 3.5 MiB.
            return Route(path: "spaces/list", feature: SpacesWire.feature, isMutation: false,
                         maximumResponseBytes: 4 * 1_024 * 1_024 + 65_536, timeout: 30)
        case .spacesGet:
            return Route(path: "spaces/get", feature: SpacesWire.feature, isMutation: false,
                         maximumResponseBytes: 524_288, timeout: 20)
        case .spacesAdd, .spacesUpdate, .spacesDelete:
            // spaces.add -> spaces/add. `schedules_unavailable` is known: nothing was scheduled for
            // add, and for delete the space is off Today already (a retry with the same
            // `operationId` finishes it; SpacesStore does).
            return Route(path: operation.rawValue.replacingOccurrences(of: ".", with: "/"),
                         feature: SpacesWire.feature, isMutation: true, maximumResponseBytes: 524_288, timeout: 20,
                         knownOutcomeCodes: Self.spacesKnownOutcomeCodes)
        case .spacesRefresh:
            // A script runs inside the request, for up to 50 seconds. `routine_failed` (502) means it
            // ran and failed: the outcome is known.
            return Route(path: "spaces/refresh", feature: SpacesWire.feature, isMutation: true,
                         maximumResponseBytes: 524_288, timeout: 60, knownOutcomeCodes: Self.spacesKnownOutcomeCodes)
        case .peopleSpeaking:
            // Sent before each message; a slow host never holds a message for long.
            return Route(path: "people/speaking", feature: "native-people-v1", isMutation: true,
                         maximumResponseBytes: 16_384, timeout: 5)
        case .agentPluginsShare:
            // Compares each copied plugin with the default agent's before linking it; up to 10 s waiting on an install.
            return Route(path: "agents/plugins/share", feature: DirectHermesAgentProfileService.pluginSharingFeature,
                         isMutation: true, maximumResponseBytes: 32_768, timeout: 30)
        // The host holds a listen up to 25 seconds; the rest is the trip there and back.
        case .liveAlertsListen:
            return Route(path: "alerts/listen", feature: BighelpLiveAlertListener.feature, isMutation: false,
                         maximumResponseBytes: 1_048_576, timeout: 40)
        case .liveAlertsAck:
            return Route(path: "alerts/ack", feature: BighelpLiveAlertListener.feature, isMutation: false,
                         maximumResponseBytes: 16_384, timeout: 5)
        case .liveAlertsStop:
            return Route(path: "alerts/stop", feature: BighelpLiveAlertListener.feature, isMutation: false,
                         maximumResponseBytes: 16_384, timeout: 5)
        case .providerSignInList:
            // Claude Code answers its own status check on the host (a few seconds at most).
            return Route(path: "provider-sign-in/list", feature: "native-provider-sign-in-v1", isMutation: false,
                         maximumResponseBytes: 65_536, timeout: 30)
        case .providerSignInStart:
            // The host waits up to 12 seconds for the provider's tool to show its link.
            return Route(path: "provider-sign-in/start", feature: "native-provider-sign-in-v1", isMutation: true,
                         maximumResponseBytes: 16_384, timeout: 30)
        case .providerSignInStatus:
            return Route(path: "provider-sign-in/status", feature: "native-provider-sign-in-v1", isMutation: false,
                         maximumResponseBytes: 16_384)
        case .providerSignInSubmit:
            return Route(path: "provider-sign-in/submit", feature: "native-provider-sign-in-v1", isMutation: true,
                         maximumResponseBytes: 16_384)
        case .providerSignInCancel:
            return Route(path: "provider-sign-in/cancel", feature: "native-provider-sign-in-v1", isMutation: true,
                         maximumResponseBytes: 16_384)
        case .boardIdentity:
            return Route(path: "board/identity", feature: "native-agent-board-v1", isMutation: false,
                         maximumResponseBytes: 2 * 1_024 * 1_024)
        case .boardRead:
            return Route(path: "board/read", feature: "native-agent-board-feedback-v1", isMutation: true,
                         maximumResponseBytes: 16_384)
        case .boardPromote:
            return Route(path: "board/promote", feature: "native-agent-board-feedback-v1", isMutation: true,
                         maximumResponseBytes: 196_608)
        case .boardAccept:
            return Route(path: "board/accept", feature: "native-agent-board-answers-v1", isMutation: true,
                         maximumResponseBytes: 196_608)
        case .boardCategories:
            return Route(path: "board/categories", feature: "native-goal-categories-v1", isMutation: true,
                         maximumResponseBytes: 65_536)
        case .workflowsStatus, .workflowsList, .workflowsGet, .workflowsDraftSave, .workflowsValidate,
             .workflowsPublish, .workflowsBind, .workflowsArchive, .workflowsRunsStart, .workflowsRunsList,
             .workflowsRunsGet, .workflowsRunsEvents, .workflowsRunsControl, .workflowsRunsSignoff,
             .workflowsArtifactsRead, .workflowsTemplatesList, .workflowsTemplatesUse:
            // workflows.runs.start -> workflows/runs/start
            let path = operation.rawValue.split(separator: ".").joined(separator: "/")
            let mutations: Set<WorkspaceOperation> = [
                .workflowsDraftSave, .workflowsPublish, .workflowsBind, .workflowsArchive, .workflowsRunsStart,
                .workflowsRunsControl, .workflowsRunsSignoff, .workflowsTemplatesUse,
            ]
            return Route(path: path, feature: workflowsFeature, isMutation: mutations.contains(operation),
                         maximumResponseBytes: 196_608)
        case .workflowsTemplatesSave, .workflowsTemplatesDelete, .workflowsPin, .workflowsUnarchive:
            let path = operation.rawValue.split(separator: ".").joined(separator: "/")
            return Route(path: path, feature: workflowsEditFeature, isMutation: true, maximumResponseBytes: 196_608)
        case .workflowsTriggerSet:
            return Route(path: "workflows/trigger/set", feature: workflowsTriggerFeature, isMutation: true,
                         maximumResponseBytes: 65_536)
        default: throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
    }

    private func check() throws {
        try Task.checkCancellation()
        guard currentOwner() == owner, owner.authority.kind == .direct else { throw WorkspaceClientError.ownerChanged }
    }

    /// Plugin codes for "this computer can't do that at all", sent before any work starts.
    static let refusedBeforeStartingCodes: Set<String> = ["runner_unavailable", "workflows_unavailable", "store_unavailable",
                                                         "bot_chat_gateway_unavailable", "spaces_unavailable",
                                                         // A failed skill upload is rolled back before the answer.
                                                         "skill_import_failed", "skill_import_unavailable"]

    /// The spaces routes' 5xx answers with a known outcome: `routine_failed` (502, Update now ran and
    /// failed) and `schedules_unavailable` (503; for delete, the space is off Today and not yet gone).
    /// Not in `refusedBeforeStartingCodes`: Workflows' triggers send `schedules_unavailable` too.
    private static let spacesKnownOutcomeCodes: Set<String> = ["routine_failed", "schedules_unavailable"]

    static func refusedBeforeStarting(_ response: DirectHermesHTTP.Response) -> Bool {
        guard let code = errorCode(response) else { return false }
        return refusedBeforeStartingCodes.contains(code)
    }

    private static func errorCode(_ response: DirectHermesHTTP.Response) -> String? {
        (try? response.object())?["error"]?.object?["code"]?.string
    }

    private func responseError(_ response: DirectHermesHTTP.Response, mutation: Bool,
                               knownOutcomeCodes: Set<String> = []) -> WorkspaceClientError {
        switch response.http.statusCode {
        case 401, 403: return .authenticationRequired
        case 412: return .conflict
        case 413: return .capacityExceeded
        case 428: return .unavailable(.unsupportedOperation)
        case 503 where Self.refusedBeforeStarting(response):
            // The plugin says so before it does anything, so the outcome is known.
            return .rejected(code: Self.errorCode(response) ?? "")
        case 500...599 where Self.errorCode(response).map({ knownOutcomeCodes.contains($0) }) == true:
            // This route's plugin sends the code only once it knows what happened.
            return .rejected(code: Self.errorCode(response))
        case 500...599: return mutation ? .outcomeUnknown : .transportUnavailable
        default: break
        }
        let failure = (try? response.object())?["error"]?.object
        let code = failure?["code"]?.string
        if let code, !code.isEmpty, code.utf8.count <= 128,
           code.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
               || (48...57).contains($0) || [45, 46, 95].contains($0) }) {
            return .rejected(code: code, message: HermesRefusalMessage(failure?["message"]?.string))
        }
        return response.http.statusCode == 404 ? .unavailable(.pluginRequired) : .invalidResponse
    }
}
