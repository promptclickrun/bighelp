import Foundation
import Observation

/// Native plugin lifecycle notifications are scoped to this authenticated socket.
@MainActor @Observable
final class OpenClawPluginCatalogSignal {
    private(set) var revision = UUID()
    func changed() { revision = UUID() }
}

/// One adapter per physical connection. Never forward an unrecognized Hermes
/// method to the Gateway (several names overlap and have different meanings).
@MainActor
final class OpenClawGateway {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]
    typealias Wire = DirectHermesWire.Message
    let connectID = UUID().uuidString
    let pluginCatalogSignal = OpenClawPluginCatalogSignal()
    /// All app model caches on this authenticated Gateway observe the same
    /// revision, including other bots and already-open chats.
    private(set) var modelCatalogRevision = UUID()
    func invalidateModelCatalog() { modelCatalogRevision = UUID() }
    var challengeSent = false
    private(set) var methods = Set<String>()
    private(set) var scopes = Set<String>()
    private var ready = false
    private var eventSequence: Int?
    let roomActivity = OpenClawRoomActivity()
    let projectState = OpenClawProjectState()
    let artifactState = OpenClawProjectArtifacts()
    var downloadArtifact: ((String, Int) async throws -> Data)?
    /// Part of a file at such an address, whose whole size is known: what a player asks for.
    var downloadPart: ((String, Range<Int>, Int) async throws -> Data)?
    var exchangeTalkOffer: ((String, String) async throws -> String)?
    var talks: [String: OpenClawTalk] = [:]
    /// Calls that closed a moment ago, for the lines they ended with.
    var pastTalks: [String: OpenClawTalk] = [:]
    var dictations: [String: OpenClawDictation] = [:]
    /// The largest frame this Gateway says it sends (hello-ok `policy.maxPayload`).
    private(set) var maximumFrameBytes = DirectHermesWire.maximumMessageBytes
    /// The most the app takes in one frame, whatever a Gateway says.
    static let largestFrameBytes = 32 * 1_024 * 1_024
    let prompts = OpenClawPrompts()
    let workspace: OpenClawWorkspace
    let call: OpenClawWorkspace.Call
    var sessions: [String: OpenClawSession] = [:]
    var helpers: [String: OpenClawSubagent] = [:]
    /// The tool each running chat is in, by session key.
    var working: [String: String] = [:]
    var coreReads: [String: (workspace: String, version: JSON)] = [:]
    var publish: (([Wire]) -> Void)?
    var questions = Set<String>()
    var keyIndex: [String: String] = [:]
    /// Runs whose end reached this socket, newest last, for any chat (`live`).
    var ended: [String] = []
    var admitting = Set<String>()
    var admissions: [String: [CheckedContinuation<Void, Never>]] = [:]
    var announcedCheckInterval: Duration = .seconds(5)
    /// How long a send waits before it asks a starting Gateway again, as the Gateway's refusal says to.
    var startupWait: Duration = .milliseconds(500)
    /// How long before a repository's branches are asked for again while the Gateway still looks for them.
    var branchesWait: Duration = .milliseconds(250)
    /// How long after a reply the chat's context use is read from its row (`meter`). The connection that
    /// makes the adapter sets it; an adapter by itself never asks.
    var usageRefreshDelay: Duration?
    /// How long a command sent for the app may take to answer. The app gives a compaction three minutes.
    var commandWait: Duration = .seconds(170)
    /// Prompts waiting to learn which conversation their key leads to, by kind and ID.
    private var uncheckedPrompts: [String: UUID] = [:]
    var sideTasks: [String: (session: OpenClawSession, child: OpenClawSession, run: String, kind: String, question: String)] = [:]

    init(scope: String, call: @escaping OpenClawWorkspace.Call) {
        workspace = OpenClawWorkspace(scope: scope, call: call)
        self.call = call
        projectState.scope = scope
        workspace.forgetProjects = { [projectState] in projectState.forget($0) }
    }

    func receive(_ frame: JSON) throws -> [Wire] {
        guard let row = frame.object else { throw DirectHermesError.invalidResponse }
        if row["type"]?.string == "res", let id = row["id"]?.string, let ok = row["ok"]?.boolean {
            if !ready {
                guard id == connectID else { throw DirectHermesError.invalidResponse }
                let hello = row["payload"]?.object
                if !ok {
                    let error = row["error"]?.object
                    if error?["code"]?.string == "NOT_PAIRED" || error?["details"]?.object?["code"]?.string == "PAIRING_REQUIRED" {
                        throw DirectHermesError.rpcRejected(code: 4030, message: HermesRefusalMessage(
                            "Approve this device in OpenClaw, then enter the Gateway token again", openClaw: true))
                    }
                    throw DirectHermesError.invalidCredentials
                }
                guard hello?["type"]?.string == "hello-ok", hello?["protocol"]?.integer == 4,
                      let auth = hello?["auth"]?.object, auth["role"]?.string == "operator",
                      let features = hello?["features"]?.object, let advertised = features["methods"]?.array,
                      let grants = auth["scopes"]?.array else { throw DirectHermesError.invalidResponse }
                methods = Set(advertised.compactMap(\.string))
                scopes = Set(grants.compactMap(\.string))
                // A clip read aloud comes whole in one frame, larger than Hermes ever
                // sends one. A frame the socket refuses ends the whole connection.
                if let largest = hello?["policy"]?.object?["maxPayload"]?.integer {
                    maximumFrameBytes = min(max(largest, DirectHermesWire.maximumMessageBytes), Self.largestFrameBytes)
                }
                workspace.sharedAvailable = methods.contains("bighelp.preferences") && canSend
                workspace.canRenameAgents = scopes.contains("operator.admin") && methods.contains("agents.update")
                workspace.canRemoveAgents = scopes.contains("operator.admin") &&
                    methods.isSuperset(of: ["config.get", "config.patch", "cron.list", "sessions.list"])
                workspace.canEditNativeSchedules = scopes.contains("operator.admin") &&
                    methods.isSuperset(of: ["cron.get", "cron.add", "cron.update", "cron.remove"])
                workspace.canRunNativeSchedules = scopes.contains("operator.admin") &&
                    methods.isSuperset(of: ["cron.get", "cron.run"])
                guard scopes.contains("operator.read") || scopes.contains("operator.admin"),
                      methods.isSuperset(of: ["agents.list", "sessions.list", "chat.history"]) else {
                    throw DirectHermesError.unsupportedAuthentication
                }
                ready = true
                return [.event(.init(type: "gateway.ready", sessionID: nil,
                                     payload: ["heartbeat": .boolean(true), "replay_epoch": .string(connectID)],
                                     sequence: nil))]
            }
            if ok { return [.result(id: id, value: row["payload"] ?? .object([:]))] }
            let error = row["error"]?.object
            // Only a proven pre-dispatch refusal may tell the journal to forget a send.
            let code: Int
            if error?["details"]?.object?["type"]?.string == "agent_file_conflict" {
                return [.failure(id: id, code: 4091, reason: nil, message: .none)]
            }
            switch error?["code"]?.string {
            case "FORBIDDEN": code = 4030
            case "METHOD_NOT_FOUND": code = -32601
            // A Gateway that is still starting takes nothing and says to ask again: Hermes' "busy".
            case "UNAVAILABLE" where error?["details"]?.object?["reason"] == .string("startup-sidecars"): code = 4009
            default: code = -32000
            }
            let details = error?["details"]?.object
            var retry: Int?
            if error?["code"] == .string("UNAVAILABLE"), error?["retryable"] == .boolean(true),
               details?["mutationAccepted"] == .boolean(false), let delay = error?["retryAfterMs"]?.integer,
               (1...10_000).contains(delay) {
                retry = delay
            }
            return [.failure(id: id, code: code, reason: nil, message: HermesRefusalMessage(error?["message"]?.string,
                openClaw: true, unacceptedMutationRetryMilliseconds: retry))]
        }
        guard ready, row["type"]?.string == "event", let name = row["event"]?.string else {
            throw DirectHermesError.invalidResponse
        }
        if let seq = row["seq"]?.integer {
            guard seq >= 0, seq < Int.max else { throw DirectHermesError.invalidResponse }
            if let previous = eventSequence, seq != previous + 1 {
                // A new socket forces durable rehydration instead of replaying a gap.
                throw DirectHermesError.disconnected(outcomeUnknown: true)
            }
            eventSequence = seq
        }
        let payload = row["payload"]?.object ?? [:]
        if name == "plugins.changed" {
            pluginCatalogSignal.changed()
            invalidateModelCatalog()
            return []
        }
        if name == "chat.metadata.changed", payload["modelCatalogChanged"] != .boolean(false) {
            invalidateModelCatalog()
        }
        if name == "talk.event" {
            for voice in talks.values { voice.receive(payload) }
            for dictation in dictations.values { dictation.receive(payload) }
            return []
        }
        if name == "chat" { for voice in talks.values { voice.observe(payload) } }
        roomActivity.observe(name, payload)
        if name == "chat" || name == "agent" { return try activity(name, payload) + noteWork(name, payload) }
        if name == "cron" || name == "cron.inventory.changed" { return [Self.changed("cron.changed")] }
        if name == "sessions.processes.changed" { return listsChanged(payload["sessionKey"]?.string ?? "") }
        if name == "session.reaction" { return reacted(payload) }
        if name == "shutdown" { throw DirectHermesError.disconnected(outcomeUnknown: true) }
        if let id = payload["id"]?.string, name.hasSuffix(".requested") || name.hasSuffix(".resolved") {
            let request = String(name.prefix(while: { $0 != "." })) + ":" + id
            uncheckedPrompts[request] = nil
            if name.hasSuffix(".requested"), let session = uncheckedSession(payload, systemAgent: name == "openclaw.approval.requested") {
                let token = UUID()
                uncheckedPrompts[request] = token
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let current = await isCurrent(session)
                    // Answered, withdrawn or sent again meanwhile.
                    guard uncheckedPrompts[request] == token else { return }
                    uncheckedPrompts[request] = nil
                    guard current == true else { return }
                    publish?(prompt(name, payload))
                }
                return []
            }
        }
        return prompt(name, payload)
    }

    /// The conversation a prompt would show in, when only its routing key says so.
    private func uncheckedSession(_ payload: Object, systemAgent: Bool = false) -> OpenClawSession? {
        let source = payload["request"]?.object ?? payload
        guard let key = source["sessionKey"]?.string, (systemAgent || sideTasks[key] == nil),
              let id = keyIndex[key], promptParent(id) != nil, let session = sessions[id] else { return nil }
        if systemAgent { return session }
        guard (source["sessionId"] ?? payload["sessionId"])?.string == nil else { return nil }
        if let run = (source["runId"] ?? payload["runId"])?.string, session.owns(run) { return nil }
        return session
    }

    /// A delegated system-agent approval can outlive a routing-key reset. The Gateway explicitly
    /// names the originating run. Only the current physical session's active run can own this card.
    func isActiveSystemRun(_ physical: String, _ run: String) -> Bool {
        guard methods.contains("approval.resolve"), scopes.contains("operator.approvals") || scopes.contains("operator.admin"),
              let session = sessions[physical], keyIndex[session.key] == physical, promptParent(physical) != nil,
              !session.commands.contains(run) else { return false }
        return session.row["activeRunIds"]?.array?.contains(.string(run)) == true
    }

    private func prompt(_ name: String, _ payload: Object) -> [Wire] {
        if ["exec.approval.requested", "plugin.approval.requested", "openclaw.approval.requested"].contains(name), prompts.needsEvidence(payload) {
            guard methods.contains("approval.get"), let key = payload["request"]?.object?["sessionKey"]?.string,
                  let id = keyIndex[key], let parent = promptParent(id) else { return [] }
            Task { @MainActor [weak self] in
                guard let self, let evidence = await self.prompts.review(payload, call: self.call),
                      self.keyIndex[key] == id, self.promptParent(id) === parent else { return }
                self.publish?(self.prompts.receive(name, payload: payload, evidence: evidence,
                    presenting: { self.promptParent($0)?.id }, systemRun: self.isActiveSystemRun, sessionID: { $0 == key ? id : nil }))
            }
            return []
        }
        return prompts.receive(name, payload: payload, presenting: { self.promptParent($0)?.id }, systemRun: isActiveSystemRun) { key in
            guard let id = self.keyIndex[key] else { return nil }
            if let task = self.sideTasks[key],
               let run = (payload["request"]?.object?["runId"] ?? payload["runId"])?.string,
               run != task.run { return nil }
            return id
        }
    }

    func promptParent(_ physicalID: String) -> OpenClawSession? {
        guard let origin = sessions[physicalID], keyIndex[origin.key] == physicalID else { return nil }
        if origin.attached { return origin }
        guard let task = sideTasks[origin.key], task.child === origin, task.session.attached,
              sessions[task.session.id] === task.session else { return nil }
        return task.session
    }

    /// What the Gateway refuses in an archived chat (`bringBack`).
    private static let startsWork: Set<String> = ["prompt.submit", "session.queue", "prompt.background", "prompt.btw",
        "slash.exec", "command.dispatch", "session.compress", "session.undo"]

    func rpc(_ method: String, _ params: Object) async throws -> JSON {
        if method == "profiles.create" {
            guard scopes.contains("operator.admin"), methods.contains("agents.create") else {
                throw WorkspaceClientError.unavailable(.unsupportedOperation)
            }
        }
        if method.hasPrefix("groups.") { return try await roomRPC(method, params) }
        switch method {
        case "client.capabilities": return .object(["accepted": .boolean(true)])
        case "gateway.capabilities": return .object(["per_session_exclusive_submit": .boolean(canSend)])
        case "session.events.since":
            let id = params["session_id"]?.string ?? ""
            if id.isEmpty {
                return .object(["epoch": .string(connectID), "latest_seq": .integer(0), "count": .integer(0),
                                "truncated": .boolean(false), "events": .array([]), "open_requests": .array([])])
            }
            guard let session = sessions[id], session.attached else { throw DirectHermesError.rpcRejected(code: 4001) }
            return session.replay(params, epoch: connectID, openRequests: prompts.openRequests(id))
        case "projects.list", "projects.create", "projects.update", "projects.set_active",
             "projects.archive", "projects.delete", "projects.get", "projects.for_cwd", "session.workspace.move",
             "projects.tree", "projects.project_sessions", "projects.add_folder", "projects.remove_folder", "projects.set_primary":
            return try await projectRPC(method, params)
        case "session.create": return try await create(params)
        case "session.list", "session.active_list", "session.most_recent": return try await list(method, params)
        case "profiles.list" where params["include_sessions"]?.boolean == true:
            // The catalog reads profiles before the first session page. Include
            // the Gateway's Main Chat on a cold connection as well as on refresh.
            guard let directory = try await workspace.rpc(method, params)?.object?["profiles"]?.array else {
                throw DirectHermesError.invalidResponse
            }
            var rows: [JSON] = []
            for item in directory {
                guard var profile = item.object, let name = profile["name"]?.string else {
                    throw DirectHermesError.invalidResponse
                }
                let sessions = try await inventory(name)
                profile["canonical_session"] = sessions.first(where: \.canonical).map { .object($0.summary) }
                rows.append(.object(profile))
            }
            return .object(["profiles": .array(rows)])
        case "commands.catalog":
            let response = try await call("commands.list", [:])
            guard let commands = response.object?["commands"]?.array else { throw DirectHermesError.invalidResponse }
            var items: [JSON] = []
            var seen = Set<String>()
            for value in commands.prefix(2048) {
                guard let command = value.object, command["scope"] != .string("native"),
                      let name = command["name"]?.string else { continue }
                let aliases = command["textAliases"]?.array?.compactMap(\.string) ?? ["/" + name]
                for alias in aliases.prefix(32) where items.count < 2048 {
                    guard alias.hasPrefix("/"), (2...128).contains(alias.utf8.count),
                          !alias.contains(where: { $0.isWhitespace || $0.isNewline }),
                          !Self.emptiesChat.contains(alias.lowercased()),
                          seen.insert(alias.lowercased()).inserted else { continue }
                    let detail = command["description"]?.string ?? ""
                    items.append(.array([.string(alias), .string(String(detail.prefix(512)))]))
                }
            }
            // Hermes' /plan is answered here (`planPrompt`), so the list offers it as Hermes' does.
            if canSend, seen.insert("/plan").inserted {
                items.append(.array([.string("/plan"), .string("Plan a task and save the plan. Nothing else is changed.")]))
            }
            return .object(["pairs": .array(items)])
        default: break
        }
        if let id = params["session_id"]?.string {
            let stored = ["session.resume", "session.archive", "session.set_hidden", "session.delete"]
            let session = try await resolve(id: id, profile: params["profile"]?.string)
            guard session.attached || stored.contains(method) else { throw DirectHermesError.rpcRejected(code: 4001) }
            if Self.startsWork.contains(method) { try await bringBack(session) }
            switch method {
            case "subagent.list", "subagent.tail", "subagent.interrupt", "subagent.steer":
                return try await subagent(session, method, params)
            case "process.list", "process.kill": return try await commands(session, method, params)
            case "message.react": return try await react(session, params)
            case "session.status":
                try await refresh(session)
                let state = session.running ? "Working" : "Idle"
                let model = session.row["model"]?.string ?? "Default model"
                return .object(["output": .string([session.title, model, state].joined(separator: " · "))])
            case "session.resume", "session.activate":
                try await open(session)
                if method == "session.resume" {
                    await prompts.pending(session.key, sessionID: id, systemRun: isActiveSystemRun, call: promptLists)
                }
                let omit = params["omit_messages"]?.boolean == true || params["defer_history"]?.boolean == true
                if !omit {
                    let messages = try await history(session)
                    var snapshot = session.snapshot(omitted: false).object ?? [:]
                    snapshot["messages"] = .array(messages)
                    snapshot["message_count"] = .integer(messages.count)
                    return .object(snapshot)
                }
                return session.snapshot(omitted: true)
            case "session.close":
                guard !session.running, !admitting.contains(id) else { throw DirectHermesError.rpcRejected(code: 4090) }
                session.attached = false
                session.staged.removeAll()
                return .object(["closed": .boolean(true)])
            case "session.history":
                // Undo and Compress read the chat back through this, and take exactly these two.
                let messages = try await history(session)
                return .object(["count": .integer(messages.count), "messages": .array(messages)])
            case "session.title", "session.set_hidden", "session.archive", "session.delete":
                return try await edit(session, fields: params, delete: method == "session.delete")
            case "prompt.submit", "session.queue", "session.steer", "session.redirect",
                 "prompt.background", "prompt.btw", "session.interrupt", "slash.exec", "command.dispatch":
                return try await turn(session, method: method, params: params)
            case "image.attach_bytes", "file.attach", "pdf.attach": return try await session.stage(method, params)
            case "model.options":
                var p = params
                p["sessionKey"] = .string(session.key)
                p["profile"] = .string(session.profile)
                p["model"] = session.row["model"]
                p["provider"] = session.row["modelProvider"]
                if let result = try await workspace.rpc(method, p) { return result }
            case "config.set", "config.get", "session.usage", "session.compress", "session.branch":
                return try await control(session, method, params)
            case "session.context_breakdown", "toolsets.list", "session.undo": return try await inspect(session, method)
            default: break
            }
        }
        if let result = try await workspace.rpc(method, params) { return result }
        throw DirectHermesError.rpcRejected(code: -32601)
    }

    func http(_ request: DirectHermesHTTPRequest) async throws -> JSON {
        if request.path == "/api/profiles/projects/tree" || request.path == "/api/profiles/sessions/pull-requests" {
            return try await projectHTTP(request)
        }
        if request.path == "/api/env", request.method == .get, methods.contains("models.authStatus") {
            guard request.query.count == 1, let item = request.query.first, item.name == "profile",
                  let profile = item.value else { throw WorkspaceClientError.invalidRequest }
            return try await workspace.providerPresence(profile)
        }
        if request.path == "/api/webhooks", request.method == .get, methods.contains("config.get") {
            return try await workspace.inboundHooks()
        }
        if request.path == "/api/config", let policy = try await approvalPolicy(request) { return policy }
        if request.path == "/api/audio/speak", request.method == .post {
            guard canSend, methods.contains("tts.speak") || methods.contains("talk.speak") else { throw DirectHermesError.rpcRejected(code: -32601) }
            return try await workspace.speech(request, supportsTalkSpeech: methods.contains("talk.speak"),
                                              supportsTTS: methods.contains("tts.speak"),
                                              supportsStatus: methods.contains("tts.status"))
        }
        if request.path == "/api/audio/tts-lease", request.method == .post, methods.contains("tts.status") {
            return try await workspace.speechLease(request)
        }
        if request.path == "/api/audio/transcribe", request.method == .post, canSend,
           methods.isSuperset(of: ["talk.session.create", "talk.session.appendAudio", "talk.session.close"]) {
            return try await transcribe(request)
        }
        if request.path == "/api/health", request.method == .get {
            _ = try await call("health", [:])
            return .object(["ok": .boolean(true), "auth_required": .boolean(true)])
        }
        if request.path == "/api/sessions" || request.path.hasPrefix("/api/sessions/") {
            return try await catalog(request)
        }
        if request.path.hasPrefix("/api/fs/"), let files = try await chatFiles(request) { return files }
        if let result = try await workspace.http(request) { return result }
        throw DirectHermesError.rpcRejected(code: -32601)
    }

    var canSend: Bool { methods.contains("chat.send") && canWrite }
    /// Management covers what write access allows.
    var canWrite: Bool { !scopes.isDisjoint(with: ["operator.write", "operator.admin"]) }

    var manifest: DirectHermesCapabilityManifest {
        let admin = scopes.contains("operator.admin")
        var supported: Set<WorkspaceCapability> = [.profilesRead, .sessionsRead, .profilesEdit]
        let reads: [WorkspaceCapability: String] = [
            .webhooksRead: "config.get", .keysRead: "models.authStatus",
            .logsRead: "logs.tail", .modelsRead: "models.list", .schedulesRead: "cron.list", .projectsRead: "projects.list",
            .systemStatus: "system.info", .memoryRead: "memory.status", .skillsRead: "skills.status", .usageRead: "sessions.usage",
            .pluginsRead: "plugins.list", .toolsetsRead: "tools.catalog", .messagingPlatformsRead: "channels.status",
            .filesRead: "agents.workspace.list", .mcpServersRead: "config.get", .configRead: "config.get"
        ]
        for (feature, name) in reads where methods.contains(name) { supported.insert(feature) }
        if canSend {
            supported.formUnion([.chatSend, .chatQueue, .attachmentsUpload])
            if methods.contains("tts.speak") || methods.contains("talk.speak") { supported.insert(.voiceOutput) }
            if methods.contains("commands.list") { supported.insert(.slashCommands) }
            if methods.contains("sessions.create") {
                supported.insert(.sessionsCreate)
                if methods.contains("sessions.describe") { supported.insert(.canonicalAgentChat) }
            }
            if methods.contains("sessions.patch") { supported.formUnion([.sessionsEdit, .sessionModelEdit, .reasoningEdit]) }
            if methods.contains("sessions.describe") || methods.isSuperset(of: ["sessions.steerActive", "sessions.steerTarget"]) {
                supported.insert(.chatSteer)
            }
            if methods.contains("chat.abort") { supported.insert(.chatStop) }
            if methods.contains("sessions.fork") { supported.insert(.sessionsFork) }
        }
        if methods.isSuperset(of: ["sessions.list", "sessions.describe", "chat.history"]) {
            supported.formUnion([.subagentsRead, .subagentTail])
            if canSend, methods.contains("chat.abort") { supported.insert(.subagentStop) }
            if canSend, methods.isSuperset(of: ["sessions.steerActive", "sessions.steerTarget"]) {
                supported.insert(.subagentSteer)
            }
        }
        if methods.isSuperset(of: ["sessions.list", "chat.history", "agents.list"]) {
            supported.formUnion([.agentToday, .agentTodayDetail])
        }
        if admin || scopes.contains("operator.approvals") {
            if !methods.isDisjoint(with: ["exec.approval.resolve", "plugin.approval.resolve", "approval.resolve"]) {
                supported.formUnion([.approvalsRead, .approvalsRespond])
            }
        }
        if methods.contains("question.resolve"), admin || scopes.contains("operator.questions") {
            supported.formUnion([.clarificationRespond, .batchClarification])
        }
        // The dashboard is projected from the same scoped catalog and prompt
        // store as Hermes. Dismissals belong to this device, not the server.
        supported.formUnion([.dashboardRead, .dashboardEdit])
        if methods.contains("agents.files.get") {
            supported.insert(.personalitiesRead)
            if admin && methods.contains("agents.files.set") {
                supported.formUnion([.personalitiesEdit, .memoryEdit])
                if methods.contains("agents.create") { supported.insert(.profilesClone) }
            }
        }
        if canSend, methods.isSuperset(of: ["sessions.create", "sessions.describe", "chat.history"]) {
            supported.insert(.watchCompanion)
        }
        if supportsTalk { supported.insert(.liveVoice) }
        supported.formUnion(roomCapabilities)
        if methods.isSuperset(of: ["sessions.diff", "sessions.describe"]) { supported.insert(.projectChangesRead) }
        if methods.isSuperset(of: ["artifacts.list", "artifacts.download", "sessions.describe"]) {
            supported.formUnion([.attachmentsDownload, .generatedMedia])
        }
        if admin {
            supported.formUnion(administrationCapabilities)
            if methods.isSuperset(of: ["projects.moveSession", "projects.moveSessionOptions", "sessions.describe", "projects.list"]) {
                supported.insert(.sessionWorkspaceEdit)
            }
            if methods.isSuperset(of: ["projects.list", "projects.register", "projects.rename"]) {
                supported.insert(.projectsEdit)
            }
            if methods.contains("agents.create") { supported.insert(.profilesCreate) }
            if methods.contains("agents.update") { supported.insert(.agentDefaultsEdit) }
            if methods.isSuperset(of: ["cron.get", "cron.add", "cron.update", "cron.remove"]) { supported.insert(.schedulesEdit) }
            if methods.isSuperset(of: ["cron.get", "cron.run"]) { supported.insert(.schedulesRun) }
        }
        return .init(perSessionExclusiveSubmit: canSend, operationAvailability: Dictionary(
            uniqueKeysWithValues: WorkspaceCapability.allCases.map {
                ($0, supported.contains($0) ? WorkspaceAvailability.available : .unavailable(.unsupportedHost))
            }))
    }
}

extension OpenClawGateway {
    /// The Gateway answers these when a voice provider has made the audio or the words of a recording,
    /// and tries the next provider when one fails. That is far slower than a call that moves JSON.
    private static let voiceWork: Set<String> = ["tts.speak", "talk.speak", "talk.session.close"]
    /// Reads that one page waits for and nothing else, slow where they scan files or ask providers.
    private static let pageReads: Set<String> = [
        "tts.status", "tts.providers", "talk.config", "talk.catalog", "sessions.usage", "usage.status",
        "models.authStatus", "sessions.search", "sessions.diff", "logs.tail", "channels.status",
        "memory.status", "plugins.list", "tools.catalog", "plugins.catalog.browse", "plugins.catalog.get", "catalog.browse", "skills.categories", "skills.search", "skills.detail", "artifacts.list", "session.reactions.list"
    ]

    /// Puts a whole checkout back on the computer. The Gateway gives it five minutes.
    private static let checkouts: Set<String> = ["worktrees.restore", "plugins.install", "plugins.setEnabled", "skills.install"]

    /// How long the app waits for an answer: what Hermes' voice routes get for voice work, else as always.
    static func secondsToAnswer(_ method: String) -> TimeInterval {
        if method == "mcp.authLogin" { return 120 }
        // A native provider wizard can wait for device/browser approval for 15 minutes.
        if method == "wizard.next" { return 910 }
        return (checkouts.contains(method) || method == "config.patch") ? 300 : voiceWork.contains(method) ? DirectHermesHTTP.longestVoiceRequestSeconds : 45
    }

    /// Whether a call that ran out of time fails by itself. Any other ends the connection, so that a
    /// fresh one settles what the chats hold. These leave nothing to settle, a late answer is dropped,
    /// and the heartbeat has ended a dead connection before they run out.
    static func expiresAlone(_ method: String) -> Bool {
        method == "mcp.authLogin" || method == "mcp.authStatus" ||
            method == "wizard.next" || method == "models.authLogin" || method == "wizard.cancel" ||
            voiceWork.contains(method) || pageReads.contains(method) || checkouts.contains(method)
    }

    /// Makes a call that has to reach the Gateway, and be answered, although its task was cancelled. The
    /// connection sends nothing for a cancelled task: a session it opened stayed open on the Gateway,
    /// and the ID of one it was opening was lost.
    func callThrough(_ method: String, _ params: Object) async throws -> JSON {
        let call = self.call
        return try await Task { try await call(method, params) }.value
    }
}
