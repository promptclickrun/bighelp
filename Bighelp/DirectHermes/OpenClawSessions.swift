import Foundation

/// Keep the physical session ID separate from the routing key. A reset can
/// change the former while retaining the latter. Refuse stale mutations.
@MainActor
final class OpenClawSession {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]
    let id: String
    let profile: String
    let key: String
    var row: Object
    var attached = false
    var runs = Set<String>()
    var acceptedRun: String?
    var lastCompletedRun: String?
    var partial: [String: String] = [:]
    /// A helper's tool calls that were shown, by call ID.
    var tools = Set<String>()
    /// The transcript entry behind each row the app was given, for reactions.
    private(set) var entries: [Int: (id: String, role: String)] = [:]
    private(set) var entryRows: [String: Int] = [:]
    /// Invalidate a pending map if a row was replaced or a newer reaction arrived.
    var reactionRevision: UInt64 = 0
    var processesChanged = false

    var said: [String: OpenClawRunText] = [:]
    /// Runs of the messages this adapter sent into a busy chat (steers, queued messages) that the
    /// Gateway has not taken yet, oldest first. It lists each beside the working run until then.
    /// A chat opened while it works starts with the runs the Gateway lists (`open`).
    var waiting: [String] = []
    /// The app was told the next waiting message's turn began, before that run sent a frame.
    var announced = false
    var announcedCheck: Task<Void, Never>?
    /// Answers that came under a run of their own while another run worked, kept for when it ends.
    var asides: [Object] = []
    /// Runs of commands the adapter sent for the app (a compaction asked for from a menu). Their answers
    /// go to the request that waits for them and are no turn of the chat.
    var commands = Set<String>()
    var commandAnswers: [String: Object] = [:]
    var commandWaits: [String: CheckedContinuation<Object, any Error>] = [:]
    /// The tool calls under way, each with the name its first frame gave it: the later ones carry no arguments
    /// to tell it by. Tool Search's `dispatch_action` has the name of the tool it runs.
    var calls: [String: (name: String, isDispatched: Bool)] = [:]
    /// Steps whose row says that another device is asked for a yes, by tool call (`noteApprovalElsewhere`), and
    /// the approvals the Gateway said were answered.
    var waitingElsewhere: [String: Object] = [:]
    var answeredApprovals = Set<String>()
    /// A name is being found for the chat.
    var naming = false
    var usageCheck: Task<Void, Never>?
    /// Runs known to belong to this conversation, not just to its routing key.
    var ownedRuns = Set<String>()
    /// Events of runs still being checked, in the order they came.
    var heldEvents: [String: [(name: String, payload: Object)]] = [:]
    var checkingRuns = Set<String>()
    var staged: [OpenClawAttachment] = []
    var sequence = 0
    var events: [Object] = []
    var replayBytes = 0

    init(id: String, profile: String, key: String, row: Object) {
        self.id = id
        self.profile = profile
        self.key = key
        self.row = row
    }

    func forgetEntry(_ number: Int) {
        if let old = entries.removeValue(forKey: number) {
            entryRows[old.id] = nil
            reactionRevision &+= 1
        }
    }

    func recordEntry(_ number: Int, _ entry: String, _ role: String) {
        if let old = entries[number], old.id != entry || old.role != role { forgetEntry(number) }
        if let other = entryRows[entry], other != number { forgetEntry(other) }
        entries[number] = (entry, role)
        entryRows[entry] = number
    }

    /// OpenClaw archived the chat by itself: nobody used it for a month, there were too many, or a restart did.
    /// Hermes marks what its own idle sweep archives (`auto_archived`) and keeps it in the lists. A reason that
    /// is missing says nothing, so that archive counts as the person's.
    var isSwept: Bool {
        guard row["archived"] == .boolean(true) else { return false }
        switch row["category"]?.string {
        case Self.putAwayMark: return false
        case Self.takenOutMark: return true
        default: return !["manual", nil].contains(row["archiveReason"]?.string)
        }
    }
    /// The person's choice for a chat that the Gateway can't take out of the archive any more: its worktree is
    /// gone, with the copy it keeps for 30 days. Put away it is in Archived Chats, taken out in the list, to read.
    static let putAwayMark = "bighelp-archived", takenOutMark = "bighelp-unarchived"
    /// Someone put the chat away.
    var isPutAway: Bool { !canonical && row["archived"] == .boolean(true) && !isSwept }

    /// The branch of the chat's own worktree, while the Gateway has it or a copy of it. Deleting the chat deletes
    /// both, pushed or not (`sessions.delete` has no option for it, and the Gateway's next cleanup takes one that
    /// was restored afterwards). What is gone already is nothing to warn of.
    var worktreeBranch: String? {
        guard !["removed-fresh", "unavailable"].contains(row["worktreeState"]?.string) else { return nil }
        return row["worktree"]?.object?["branch"]?.string
    }

    var running: Bool { acceptedRun != nil || !runs.isEmpty || announced || row["hasActiveRun"]?.boolean == true }

    func owns(_ run: String) -> Bool {
        ownedRuns.contains(run) || row["activeRunIds"]?.array?.contains(.string(run)) == true
    }

    func own(_ run: String) {
        if ownedRuns.count >= 1_024 { ownedRuns.removeAll() }
        ownedRuns.insert(run)
    }

    /// Earlier releases created private chats with these keys. Keep them as ordinary
    /// conversations, including their existing labels, archived state and history.
    static func isLegacyBotChat(_ key: String) -> Bool {
        key.range(of: #":bighelp:bot-chat(-[1-9][0-9]{0,5})?$"#, options: .regularExpression) != nil
    }

    /// Set only from a verified Gateway row and the corresponding agent's routing configuration.
    var canonical = false
    /// A fresh native row may classify an ordinary chat as Main after the routing configuration
    /// changes. Protect it from edits even before the roster has verified its new canonical key.
    var isProtectedMain: Bool {
        canonical || row["isMain"] == .boolean(true) || row["classification"] == .string("main")
    }
    // A previous Bot Chat may have been hidden from Chats because tapping the bot
    // opened it. Once that tap opens Main, the old chat needs its own visible row.
    var hidden: Bool { !canonical && !Self.isLegacyBotChat(key) && row["category"] == .string("bighelp-hidden") }
    var title: String {
        if canonical { return "Main Chat" }
        let name = row["label"]?.string ?? row["displayName"]?.string ?? row["derivedTitle"]?.string
        if Self.isLegacyBotChat(key), name == nil || name == "Bot Chat" {
            let suffix = key.components(separatedBy: "bot-chat").last ?? ""
            return suffix.isEmpty ? "Bot Chat (legacy)" : "Bot Chat (legacy \(suffix.dropFirst()))"
        }
        return name ?? "New chat"
    }
    var summary: Object {
        let updated = row["updatedAt"]?.number ?? 0
        var result: Object = [
            "id": .string(id), "session_key": .string(id), "profile": .string(profile),
            "title": .string(title), "source": .string("bighelp"), "is_active": .boolean(running),
            "openclaw_main": .boolean(canonical), "hidden": .boolean(hidden), "pinned": row["pinned"] ?? .boolean(false),
            // Preserve the Main Chat in the catalog even when the provider has paused it.
            // Starting work on an archived Main Chat still requires a restore in OpenClaw.
            "archived": canonical ? .boolean(false) : row["archived"] ?? .boolean(false), "unread": row["unread"] ?? .boolean(false),
            "started_at": .number((row["createdAt"]?.number ?? updated) / 1000),
            "last_active": .number((row["lastActivityAt"]?.number ?? updated) / 1000)
        ]
        if isSwept, !canonical { result["auto_archived"] = .boolean(true) }
        result["openclaw_worktree_branch"] = worktreeBranch.map(JSON.string)
        result["preview"] = row["lastMessagePreview"]
        result["cwd"] = row["workspaceDir"] ?? row["spawnedCwd"] ?? row["cwd"] ?? row["sessionRoot"]
        result["model"] = row["model"]
        result["message_count"] = row["messageCount"] ?? row["hasMessages"]?.boolean.map { .integer($0 ? 1 : 0) }
        return result
    }

    func snapshot(omitted: Bool) -> JSON {
        var info: Object = [
            "profile_name": .string(profile), "stored_session_id": .string(id),
            "running": .boolean(running), "title": .string(title), "openclaw_main": .boolean(canonical),
            "service_tier": .string(row["effectiveFastMode"]?.boolean == true ? "priority" : "normal")
        ]
        info["model"] = row["model"]
        info["provider"] = row["modelProvider"]
        info["cwd"] = summary["cwd"]
        // A chat with a worktree of its own works outside the project's folder that was asked for.
        info["openclaw_project_root"] = row["worktree"]?.object?["repoRoot"]
        let level = row["thinkingLevel"]?.string ?? row["thinkingDefault"]?.string ?? ""
        info["reasoning_effort"] = .string(level == "off" ? "none" : level)
        info["usage"] = usage().map(JSON.object)
        var result: Object = [
            "session_id": .string(id), "session_key": .string(id), "stored_session_id": .string(id),
            "info": .object(info), "running": .boolean(running), "messages": .array([]),
            "messages_omitted": .boolean(omitted)
        ]
        if !omitted { result["message_count"] = .integer(0) }
        return .object(result)
    }

    /// The chat's context use in Hermes' words, from the Gateway's own count: what its last request to the
    /// model took of the model's window. The Gateway does not know it before a first reply or after a
    /// compaction made by command; `known` is what the compaction itself reported then.
    func usage(used known: Int? = nil) -> Object? {
        let counted = row["totalTokensFresh"] == .boolean(true) ? row["totalTokens"]?.integer : nil
        guard let window = row["contextTokens"]?.integer, window > 0, let used = counted ?? known, used >= 0 else {
            return nil
        }
        var usage: Object = ["context_used": .integer(used), "context_max": .integer(window),
            "context_percent": .integer(min(100, Int((Double(used) / Double(window) * 100).rounded())))]
        usage["model"] = row["model"]
        usage["compressions"] = row["compactionCount"]
        return usage
    }

    var usage: Object? { usage() }

    /// A chat's name from its first message, as Hermes' instant title is made: the first line that says
    /// something, cut at a word. A command or a message that is only a file names nothing.
    static func derivedTitle(_ text: String) -> String? {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        guard let line = lines.first(where: { line in
            !line.isEmpty && !line.hasPrefix("@file:") && !line.hasPrefix("@image:")
                && line.wholeMatch(of: /\[(File|Video|Image) attached[^\]]*\]/) == nil
        }), !line.hasPrefix("/"), !line.hasPrefix("!") else { return nil }
        guard line.count > 48 else { return line }
        let cut = line.prefix(48)
        let words = cut.lastIndex(of: " ").map { cut[..<$0] }
        let kept = words.map { $0.count > 24 ? $0 : cut } ?? cut
        return kept.trimmingCharacters(in: CharacterSet(charactersIn: " ,.;:—-")) + "…"
    }
}

extension OpenClawGateway {
    @discardableResult
    func remember(_ row: Object, profile: String) throws -> OpenClawSession {
        guard let key = row["key"]?.string, !key.isEmpty, key.utf8.count <= 512,
              let id = row["sessionId"]?.string, !id.isEmpty, id.utf8.count <= 512,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [45, 95].contains($0) }) else {
            throw DirectHermesError.invalidResponse
        }
        let session = sessions[id] ?? OpenClawSession(id: id, profile: profile, key: key, row: row)
        guard session.profile == profile, session.key == key else { throw DirectHermesError.identityChanged }
        if let replaced = keyIndex[key], replaced != id { retire(replaced) }
        var current = live(row)
        current["sessionRoot"] = row["sessionRoot"] ?? session.row["sessionRoot"]
        session.row = current
        sessions[id] = session
        keyIndex[key] = id
        session.canonical = workspace.ownsMain(row, profile: profile)
        if session.canonical {
            workspace.canonicalSessions[profile] = id
        } else if workspace.canonicalSessions[profile] == id {
            workspace.canonicalSessions[profile] = nil
        }
        return session
    }

    /// Another device reset this chat: its key now leads to a new conversation. Nothing that arrives
    /// for the key may reach the old one, and its open prompts end.
    func retire(_ id: String) {
        guard let session = sessions.removeValue(forKey: id) else { return }
        if keyIndex[session.key] == id { keyIndex[session.key] = nil }
        if workspace.canonicalSessions[session.profile] == id { workspace.canonicalSessions[session.profile] = nil }
        let ended = prompts.end(physicalID: id)
        if !ended.isEmpty { publish?(ended) }
    }

    /// Whether the key still leads to this conversation. Nil when the Gateway didn't say.
    func isCurrent(_ session: OpenClawSession) async -> Bool? {
        do {
            try await refresh(session)
            return true
        } catch DirectHermesError.rpcRejected(code: 4001, _) {
            if sessions[session.id] === session { retire(session.id) }
            return false
        } catch { return nil }
    }

    func refresh(_ session: OpenClawSession) async throws {
        let reply = try await call("sessions.describe", ["key": .string(session.key)])
        guard let row = reply.object?["session"]?.object, row["sessionId"]?.string == session.id,
              row["key"]?.string == session.key, sessions[session.id] === session,
              !session.canonical || workspace.ownsMain(row, profile: session.profile) else {
            if session.canonical, sessions[session.id] === session { retire(session.id) }
            throw DirectHermesError.rpcRejected(code: 4001)
        }
        var current = live(row)
        current["sessionRoot"] = row["sessionRoot"] ?? session.row["sessionRoot"]
        session.row = current
        if let active = current["activeRunIds"]?.array {
            let cancelled = prompts.reconcileSystemRuns(physicalID: session.id, active: Set(active.compactMap(\.string)))
            if !cancelled.isEmpty { publish?(cancelled) }
        }
    }

    /// The Gateway's list and describe replies can name a run as active for a moment after its end
    /// reached this socket. Nothing would end it here a second time, so what was seen ending wins.
    func live(_ row: Object) -> Object {
        guard let listed = row["activeRunIds"]?.array,
              listed.contains(where: { $0.string.map(ended.contains) ?? false }) else { return row }
        var row = row
        let active = listed.filter { !($0.string.map(ended.contains) ?? false) }
        row["activeRunIds"] = .array(active)
        if active.isEmpty { row["hasActiveRun"] = .boolean(false) }
        return row
    }

    func finished(_ run: String) {
        ended.append(run)
        if ended.count > 64 { ended.removeFirst() }
    }

    /// Hermes names a new chat from its first message. The Gateway names only the chats its own apps make,
    /// so a chat made here stayed "New chat". Its name is the Gateway's own title for the message where the
    /// Gateway has a small model for such work, else the message's first line.
    func name(_ session: OpenClawSession, after text: String) {
        guard !session.naming, !session.canonical, session.key.contains(":bighelp:"), !OpenClawSession.isLegacyBotChat(session.key),
              session.row["label"]?.string == nil, session.row["displayName"]?.string == nil,
              methods.contains("sessions.patch"), let derived = OpenClawSession.derivedTitle(text) else { return }
        session.naming = true
        Task { @MainActor [weak self, weak session] in
            defer { session?.naming = false }
            guard let self, let session else { return }
            var title = derived
            let agent = session.key.split(separator: ":").dropFirst().first.map(String.init) ?? ""
            if methods.contains("sessions.title.prepare"), !agent.isEmpty,
               let written = (try? await call("sessions.title.prepare", ["agentId": .string(agent),
                    "message": .string(String(text.prefix(1_000)))]))?.object?["title"]?.string?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
               !written.isEmpty, written.count <= 120, !written.contains(where: \.isNewline) {
                title = written
            }
            // A chat's name is its label, which an agent may use once: a chat that starts as another did
            // gets a number. Avoid suggesting the Main Chat’s name for a new conversation.
            let used = Set(sessions.values.filter { $0.profile == session.profile }.compactMap { $0.row["label"]?.string } + ["Main Chat"])
            var number = 1
            for _ in 0..<4 {
                while used.contains(number == 1 ? title : "\(title) \(number)") { number += 1 }
                let label = number == 1 ? title : "\(title) \(number)"
                guard sessions[session.id] === session, session.row["label"]?.string == nil else { return }
                do {
                    let reply = try await call("sessions.patch", ["key": .string(session.key),
                        "expectedSessionId": .string(session.id), "label": .string(label)])
                    guard reply.object?["ok"]?.boolean == true, sessions[session.id] === session else { return }
                    session.row["label"] = .string(label)
                    if session.attached { publish?([session.event("session.title", ["title": .string(label)])]) }
                    return
                } catch DirectHermesError.rpcRejected(_, let refusal) where refusal.text?.hasPrefix("label already in use") == true {
                    number += 1
                } catch {
                    return
                }
            }
        }
    }

    /// The Gateway counts a reply's tokens on the chat's row, not in its frames, and its rows lag its
    /// frames. So the row is read a moment after a reply ends, and the app gets the count as Hermes sends
    /// one: with `session.info`.
    func meter(_ session: OpenClawSession) {
        guard let delay = usageRefreshDelay, methods.contains("sessions.describe") else { return }
        session.usageCheck?.cancel()
        session.usageCheck = Task { @MainActor [weak self, weak session] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, let session, sessions[session.id] === session, session.attached,
                  !session.running, (try? await refresh(session)) != nil, !session.running else { return }
            let events = inform(session)
            if !events.isEmpty { publish?(events) }
        }
    }

    func inform(_ session: OpenClawSession, used: Int? = nil) -> [Wire] {
        guard let usage = session.usage(used: used) else { return [] }
        return [session.event("session.info", ["running": .boolean(session.running), "stored_session_id": .string(session.id),
            "profile_name": .string(session.profile), "usage": .object(usage)])]
    }

    func resolve(id: String, profile: String?) async throws -> OpenClawSession {
        if sessions[id] == nil, let profile { _ = try await inventory(profile) }
        guard let session = sessions[id], profile == nil || profile == session.profile else {
            throw DirectHermesError.rpcRejected(code: 4001, message: HermesRefusalMessage("not_found", openClaw: true))
        }
        if session.canonical, !workspace.ownsMain(session.row, profile: session.profile) {
            retire(id)
            throw DirectHermesError.rpcRejected(code: 4001)
        }
        return session
    }

    /// Main exists as a routing key before its first physical session. Only an explicit
    /// open may materialize it, and only after the Gateway confirms that key is empty.
    private func mainChat(_ profile: String, creatingWith intent: String? = nil) async throws -> OpenClawSession? {
        let agents = try await workspace.roster(refresh: true)
        guard let agent = agents.first(where: { $0.profile == profile }), let key = agent.mainSessionKey,
              methods.contains("sessions.describe") else {
            throw Self.kept("This Gateway has no verified Main Chat for this bot")
        }
        let request: Object = ["key": .string(key)]
        var result = try await call("sessions.describe", request).object?["session"]
        guard try await workspace.agent(profile).mainSessionKey == key else { throw WorkspaceClientError.ownerChanged }
        var expectedID: String?
        if result == .null {
            if let previous = keyIndex[key] { retire(previous) }
            workspace.canonicalSessions[profile] = nil
            guard let intent else { return nil }
            guard canSend, methods.contains("sessions.create") else { throw DirectHermesError.rpcRejected(code: 4030) }
            // An explicit key is essential. Omit label, display name, model, category,
            // workspace and parent so another client winning this race keeps its settings.
            let made = try await untilStarted("sessions.create", [
                "key": .string(key), "agentId": .string(agent.id), "idempotencyKey": .string(intent)
            ]).object
            guard made?["ok"] == .boolean(true), made?["key"] == .string(key),
                  let id = made?["sessionId"]?.string, made?["entry"]?.object?["sessionId"] == .string(id) else {
                throw DirectHermesError.invalidResponse
            }
            expectedID = id
            result = try await call("sessions.describe", request).object?["session"]
        }
        guard let row = result?.object, agent.ownsMain(row), workspace.ownsMain(row, profile: profile),
              expectedID == nil || row["sessionId"]?.string == expectedID else {
            if let previous = keyIndex[key] { retire(previous) }
            workspace.canonicalSessions[profile] = nil
            throw DirectHermesError.invalidResponse
        }
        return try remember(row, profile: profile)
    }

    func create(_ params: Object, parent: OpenClawSession? = nil, side: Bool = false) async throws -> JSON {
        let profile = params["profile"]?.string ?? parent?.profile ?? "default"
        let intent = params["idempotency_key"]?.string ?? params["request_id"]?.string ?? UUID().uuidString
        guard let uuid = UUID(uuidString: intent) else { throw DirectHermesError.invalidResponse }
        if params["openclaw_main"] != nil {
            guard params["openclaw_main"] == .boolean(true), parent == nil, !side else {
                throw WorkspaceClientError.invalidRequest
            }
            guard let session = try await mainChat(profile, creatingWith: intent) else { throw DirectHermesError.invalidResponse }
            attachVerifiedSession(session)
            // Another device could have opened the same key first. Never report an empty
            // transcript just because this device asked for the first chat.
            return session.snapshot(omitted: true)
        }
        // A pending request from an earlier app version cannot create another private
        // Bot Chat or claim a title as proof of the native conversation's identity.
        if params["hidden"] == .boolean(true), params["title"] == .string("Main Chat") || params["title"] == .string("Bot Chat") {
            throw WorkspaceClientError.invalidRequest
        }
        let agent = try await workspace.agentID(profile)
        let namespace = side ? "bighelp-side" : "bighelp"
        let key = "agent:\(agent):\(namespace):" + uuid.uuidString.lowercased()
        var request: Object = ["key": .string(key), "agentId": .string(agent), "idempotencyKey": .string(intent)]
        request["displayName"] = params["title"]
        if let folder = params["cwd"]?.string {
            request.merge(try await place(in: folder, worktree: params["openclaw_worktree"], agent: agent)) { _, new in new }
        }
        request["fastMode"] = params["fast"]
        if let level = (params["reasoning_effort"] ?? params["reasoning"])?.string {
            request["thinkingLevel"] = .string(level == "none" ? "off" : level)
        }
        if let model = params["model"]?.string {
            request["model"] = .string((params["provider"]?.string.map { $0 + "/" } ?? "") + model)
        }
        if let parent {
            request["parentSessionKey"] = .string(parent.key)
            request["fork"] = .boolean(true)
            // The controller may be finishing cleanup after sending the final
            // text. The branch path verifies the copied prefix before use.
            // A side task is asked for while the chat works, and the Gateway
            // forks a working chat only from its last finished turn.
            if !side || parent.running { request["forkFrom"] = .string("last-completed") }
        }
        let reply: JSON
        do {
            reply = try await untilStarted("sessions.create", request)
        } catch DirectHermesError.rpcRejected(code: -32000, _) where side && request["forkFrom"] == nil {
            // The chat began to work after the app last heard of it. Nothing was made.
            request["forkFrom"] = .string("last-completed")
            reply = try await untilStarted("sessions.create", request)
        } catch DirectHermesError.rpcRejected(_, let message) where message.text?.hasPrefix("Worktree base ref does not resolve") == true {
            // The Gateway's own words go on with Git's.
            let base = request["worktreeBaseRef"]?.string ?? ""
            throw DirectHermesError.rpcRejected(code: 4030, message: HermesRefusalMessage(
                "The branch \(base) is not in this project on the computer. Pick another branch", openClaw: true))
        } catch DirectHermesError.rpcRejected(code: 4030, _) where request["cwd"] != nil {
            // The Gateway takes any folder only from an admin pairing. Nothing was made.
            throw DirectHermesError.rpcRejected(code: 4030, message: HermesRefusalMessage(
                "This folder is not in a project, so a chat in it needs this computer added with Manage this Gateway on",
                openClaw: true))
        }
        guard let created = reply.object,
              created["ok"]?.boolean == true, created["key"]?.string == key,
              var row = created["entry"]?.object, let id = created["sessionId"]?.string,
              row["sessionId"]?.string == id else { throw DirectHermesError.invalidResponse }
        row["key"] = .string(key)
        row["model"] = created["resolved"]?.object?["model"]
        row["modelProvider"] = created["resolved"]?.object?["modelProvider"]
        let session = try remember(row, profile: profile)
        session.attached = !side
        return session.snapshot(omitted: false)
    }

    /// Where a new chat works. An ordinary pairing names a folder only by its project: `cwd` outside the
    /// bots' own workspaces needs an admin one. A worktree is made with its chat, in one step and for
    /// either pairing: made before, it belongs to nobody and only an admin can start a chat in it.
    private func place(in folder: String, worktree: JSON?, agent: String) async throws -> Object {
        guard worktree != nil || !scopes.contains("operator.admin") else { return ["cwd": .string(folder)] }
        // A folder that is no project may still be in a bot's workspace, and a list that can't be read
        // says nothing about it: the Gateway decides.
        let project = methods.contains("projects.list") ? (try? await projectRecords(agent))?.first {
            $0["repoRoot"]?.string?.utf8.elementsEqual(folder.utf8) == true
        } : nil
        var place: Object = [:]
        if let id = project?["id"] { place["projectId"] = id } else { place["cwd"] = .string(folder) }
        guard let worktree else { return place }
        guard let choice = worktree.object, let name = choice["name"]?.string,
              name.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,63}/) != nil else { throw WorkspaceClientError.invalidRequest }
        place["worktree"] = .boolean(true)
        place["worktreeName"] = .string(name)
        place["worktreeBaseRef"] = choice["base"]
        return place
    }

    /// Filter before applying Bighelp's offsets. Never include another bot's
    /// sessions, background workers, or a messaging channel's conversations.
    func inventory(_ profile: String) async throws -> [OpenClawSession] {
        let owner = try await workspace.agent(profile)
        let agent = owner.id
        var result: [OpenClawSession] = []
        var seen = Set<String>()
        var offset = 0
        repeat {
            let envelope = try await call("sessions.list", [
                "agentId": .string(agent), "limit": .integer(200), "offset": .integer(offset),
                "archived": .string("all"), "includeLastMessage": .boolean(true)
            ]).object
            guard let rows = envelope?["sessions"]?.array, rows.count <= 200 else {
                throw DirectHermesError.invalidResponse
            }
            for entry in rows {
                guard let row = entry.object, owner.listsChat(row), let key = row["key"]?.string,
                      row["sessionId"]?.string != nil, seen.insert(key).inserted else { continue }
                result.append(try remember(row, profile: profile))
            }
            if envelope?["hasMore"]?.boolean != true { break }
            guard let next = envelope?["nextOffset"]?.integer, next > offset, next < 10_000 else {
                throw DirectHermesError.messageTooLarge
            }
            offset = next
        } while true
        workspace.canonicalSessions[profile] = result.first(where: \.canonical)?.id
        return result
    }

    func list(_ method: String, _ params: Object) async throws -> JSON {
        let profile = params["profile"]?.string ?? "default"
        let list: [OpenClawSession]
        if method == "session.active_list" {
            // Every profile sharing this physical socket, never another device's
            // unclaimed activity or a background run.
            list = sessions.values.filter { $0.attached && (params["profile"] == nil || $0.profile == profile) }
                .sorted { $0.id < $1.id }
        } else if method == "session.list", params["openclaw_main"] == .boolean(true) {
            // Title searches still return any chat the person named “Main Chat”.
            list = try await mainChat(profile).map { [$0] } ?? []
        } else {
            list = try await inventory(profile)
        }
        if method == "session.most_recent" {
            return .object(["session_id": list.first(where: { !$0.hidden && !$0.isPutAway }).map { .string($0.id) } ?? .null])
        }
        if method == "session.active_list" {
            let rows = list.map { session -> JSON in
                let summary = session.summary
                return .object(["id": .string(session.id), "session_key": .string(session.id),
                    "title": .string(session.title), "preview": .string(summary["preview"]?.string ?? ""),
                    "started_at": summary["started_at"] ?? .null, "last_active": summary["last_active"] ?? .null,
                    "message_count": summary["message_count"]?.integer.map(JSON.integer) ?? .integer(0),
                    "model": .string(summary["model"]?.string ?? ""),
                    "status": .string(session.running ? "working" : "idle"),
                    "current": .boolean(params["current_session_id"]?.string == session.id)])
            }
            return .object(["sessions": .array(rows)])
        }
        let title = params["title"]?.string
        let matches = list.filter {
            (!$0.hidden || params["include_hidden"]?.boolean == true) &&
                (title == nil || $0.title == title)
        }
        return .object(["sessions": .array(matches.dropFirst(max(0, params["offset"]?.integer ?? 0))
            .prefix(max(0, params["limit"]?.integer ?? 200)).map { .object($0.summary) })])
    }

    func edit(_ session: OpenClawSession, fields: Object, delete: Bool = false) async throws -> JSON {
        let id = session.id
        guard fields["expected_revision"] == nil, fields["expected_generation"] == nil else {
            throw DirectHermesError.rpcRejected(code: 4090)
        }
        let affectsMain = delete || fields["hidden"] != nil || fields["archived"] != nil || fields["title"] != nil
        if affectsMain {
            let refusal = delete ? "A bot's main chat can't be deleted" : "The Main Chat is managed by OpenClaw"
            if session.isProtectedMain { throw Self.kept(refusal) }
            // The key may have become Main since this row was listed. Check the live
            // native identity and classification before any protected mutation, not on sends.
            try await refresh(session)
            if session.isProtectedMain { throw Self.kept(refusal) }
        }
        var patch: Object = ["key": .string(session.key), "expectedSessionId": .string(id)]
        if delete {
            try requireDeletable(session)
            if !scopes.contains("operator.admin") { patch["archivedOnly"] = .boolean(true) }
            let reply = try await call("sessions.delete", patch)
            guard reply.object?["deleted"]?.boolean == true else { throw DirectHermesError.invalidResponse }
            retire(id)
            return .object(["ok": .boolean(true), "deleted": .string(id), "session_id": .string(id)])
        }
        if OpenClawSession.isLegacyBotChat(session.key), fields["hidden"] == .boolean(true) {
            throw Self.kept("Archive this older chat to put it away")
        }
        let mark = session.row["category"]?.string
        let isMarked = [OpenClawSession.putAwayMark, OpenClawSession.takenOutMark].contains(mark)
        if fields["archived"] == .boolean(true), session.isSwept, session.row["worktree"] != nil, mark == nil || isMarked {
            // It is in the archive already. Taking it out only to put it back would check out the whole worktree.
            return try await choose(OpenClawSession.putAwayMark, for: session, archived: true)
        }
        // The Gateway pins no archived chat, and one it archived itself would stay its own and not the person's.
        if fields["pinned"] == .boolean(true) || fields["archived"] == .boolean(true) { try await bringBack(session) }
        if affectsMain, session.isProtectedMain { throw Self.kept("The Main Chat is managed by OpenClaw") }
        let title = fields["title"]?.string
        if let title, title != session.title { patch["label"] = .string(title) }
        if let hides = fields["hidden"]?.boolean, hides != session.hidden {
            // Preserve categories managed by other clients.
            if let category = session.row["category"]?.string,
               !["bighelp-hidden", "bighelp-retired", "bighelp-shown"].contains(category), !isMarked {
                throw DirectHermesError.rpcRejected(code: 4090)
            }
            patch["category"] = hides ? .string("bighelp-hidden") : .null
        }
        for key in ["pinned", "unread", "archived"] { patch[key] = fields[key] }
        if fields["archived"] != nil, isMarked, patch["category"] == nil { patch["category"] = .null }
        if patch.count > 2 {
            let reply: JSON
            do { reply = try await call("sessions.patch", patch) } catch DirectHermesError.rpcRejected(_, let refusal)
                where fields["archived"] == .boolean(false) && Self.saysCopyIsGone(refusal) && (mark == nil || isMarked) {
                return try await choose(OpenClawSession.takenOutMark, for: session, archived: false)
            }
            guard reply.object?["ok"]?.boolean == true else { throw DirectHermesError.invalidResponse }
            try await refresh(session)
            for field in ["category", "pinned", "unread", "archived"] {
                if let expected = patch[field], (session.row[field] ?? .null) != expected {
                    throw DirectHermesError.rpcRejected(code: 4090)
                }
            }
        }
        return receipt(session)
    }

    private func receipt(_ session: OpenClawSession) -> JSON {
        .object(session.summary.merging(["ok": .boolean(true), "session_id": .string(session.id), "pending": .boolean(false)]) { $1 })
    }

    private func choose(_ mark: String, for session: OpenClawSession, archived: Bool) async throws -> JSON {
        let reply = try await call("sessions.patch", ["key": .string(session.key),
            "expectedSessionId": .string(session.id), "category": .string(mark)])
        guard reply.object?["ok"]?.boolean == true else { throw DirectHermesError.invalidResponse }
        try await refresh(session)
        return .object((receipt(session).object ?? [:]).merging(["archived": .boolean(archived)]) { $1 })
    }

    /// "… is missing or expired", "… is missing or unavailable", and "source repository is missing".
    private static func saysCopyIsGone(_ refusal: HermesRefusalMessage) -> Bool {
        refusal.text?.wholeMatch(of: /Session worktree (snapshot|source repository) is missing.*/) != nil
    }

    /// Takes a chat that OpenClaw archived by itself out of the archive. The Gateway starts no work in an archived
    /// chat ("Restore it before starting new work"), and a worktree the chat had comes back with it.
    func bringBack(_ session: OpenClawSession) async throws {
        if session.isProtectedMain, session.row["archived"] == .boolean(true) {
            throw Self.kept("This Main Chat is archived. Restore it in OpenClaw before sending a message")
        }
        guard session.isSwept else { return }
        do {
            let reply = try await call("sessions.patch", ["key": .string(session.key),
                "expectedSessionId": .string(session.id), "archived": .boolean(false)])
            guard reply.object?["ok"]?.boolean == true else { throw DirectHermesError.invalidResponse }
        } catch DirectHermesError.rpcRejected(_, let refusal) {
            if Self.saysCopyIsGone(refusal) { throw Self.kept(worktreeGone(kept: false)) }
            throw Self.kept("OpenClaw archived this chat because nobody used it for a while, and it could not be brought back"
                + (refusal.text.map { ": " + $0 } ?? ""))
        }
        try await refresh(session)
    }

    /// The Gateway never deletes a bot's main chat, and deletes a chat that isn't archived only for an admin
    /// pairing. Said before anything is sent, in plain words.
    private func requireDeletable(_ session: OpenClawSession) throws {
        if session.isProtectedMain {
            throw Self.kept("A bot's main chat can't be deleted")
        }
        if !scopes.contains("operator.admin"), session.row["archived"] != .boolean(true) {
            throw Self.kept("Deleting a chat that isn't archived needs this computer added with Manage this Gateway on")
        }
    }

    private static func short(_ title: String) -> String { title.count > 60 ? title.prefix(59) + "…" : title }

    private static func kept(_ words: String) -> DirectHermesError {
        .rpcRejected(code: 4030, message: HermesRefusalMessage(words, openClaw: true))
    }

    private func search(_ candidates: [OpenClawSession], profile: String, query: String, limit: Int) async throws -> JSON {
        guard !query.isEmpty, query.utf8.count <= 4096 else { throw WorkspaceClientError.invalidRequest }
        var snippets: [String: String] = [:]
        if methods.contains("sessions.search"), !candidates.isEmpty {
            let agent = try await workspace.agentID(profile)
            for start in stride(from: 0, to: candidates.count, by: 200) {
                let batch = candidates.dropFirst(start).prefix(200)
                let keys = Dictionary(uniqueKeysWithValues: batch.map { ($0.key, $0.id) })
                let response = try await call("sessions.search", [
                    "agentId": .string(agent), "query": .string(query), "limit": .integer(min(25, limit)),
                    "sessionKeys": .array(batch.map { .string($0.key) })
                ])
                guard let hits = response.object?["results"]?.array, hits.count <= min(25, limit) else {
                    throw DirectHermesError.invalidResponse
                }
                // A key may have been reset between inventory and the search.
                for hit in hits {
                    guard let fields = hit.object, let key = fields["sessionKey"]?.string,
                          let id = fields["sessionId"]?.string, keys[key] == id, keyIndex[key] == id,
                          snippets[id] == nil, let snippet = fields["snippet"]?.string else { continue }
                    snippets[id] = String(snippet.prefix(2000))
                }
                if snippets.count >= limit { break }
            }
        }
        var results: [JSON] = []
        for session in candidates {
            guard let current = sessions[session.id], session === current, !current.hidden,
                  snippets[session.id] != nil || session.title.localizedCaseInsensitiveContains(query) ||
                    session.row["lastMessagePreview"]?.string?.localizedCaseInsensitiveContains(query) == true else { continue }
            var row = session.summary
            row["snippet"] = snippets[session.id].map(JSON.string) ?? row["preview"]
            results.append(.object(row))
            if results.count == limit { break }
        }
        return .object(["results": .array(results)])
    }

    /// Settings › Chat › Clean up chats. Hermes answers these from its chat store; here each is read
    /// from the bot's own chat list, and a delete is one `sessions.delete` per chat with the ID it
    /// was listed under, so a chat that changed since is refused by the Gateway.
    private func cleanup(_ request: DirectHermesHTTPRequest, route: String, profile: String) async throws -> JSON {
        let chats = try await inventory(profile)
        // A blank chat on screen, or a chat that works, is still in use.
        func idle(_ chat: OpenClawSession) -> Bool { !chat.attached && !chat.running }
        // A pin says "keep", as on Hermes, and the Gateway never deletes a bot's main chat. A chat with a
        // worktree goes only when someone picks it: its age says nothing about work that was never pushed.
        func mayGo(_ chat: OpenClawSession) -> Bool {
            !chat.canonical && !OpenClawSession.isLegacyBotChat(chat.key) && chat.row["pinned"] != .boolean(true) && chat.row["isMain"] != .boolean(true)
                && chat.worktreeBranch == nil
        }
        func remove(_ targets: [OpenClawSession]) async throws -> JSON {
            // Hermes deletes a selection in one step. Here each chat goes by itself, so what is known to be
            // refused is refused before the first one is gone.
            for chat in targets { try requireDeletable(chat) }
            for (done, chat) in targets.enumerated() {
                do { _ = try await edit(chat, fields: [:], delete: true) } catch DirectHermesError.rpcRejected(_, let refusal) {
                    let words = refusal.text ?? ""
                    let reason = words.contains("still active") ? "it is still working. Try again in a moment"
                        : words.contains("changed before deletion") ? "it changed in the meantime. Refresh, and look at it again"
                        : words
                    guard targets.count > 1 else { throw Self.kept("This chat stays: \(reason)") }
                    throw Self.kept("\(done) of \(targets.count) chats deleted. “\(Self.short(chat.title))” and what came after it stay: \(reason)")
                }
            }
            return .integer(targets.count)
        }
        // Only a chat the Gateway says has no messages. A row that doesn't say is never "empty", and one made
        // within the hour can be open on another device, with a message half typed.
        let anHourAgo = (Date().timeIntervalSince1970 - 3_600) * 1_000
        let blank = chats.filter {
            $0.row["hasMessages"] == .boolean(false) && ($0.row["createdAt"]?.number ?? .infinity) < anHourAgo
                && $0.row["archived"] != .boolean(true) && mayGo($0) && idle($0)
        }
        switch (request.method, route) {
        case (.get, "stats"):
            let archived = chats.filter { $0.row["archived"] == .boolean(true) }.count
            // The Gateway's list says whether a chat has messages, not how many.
            let messages = chats.reduce(0) { $0 + ($1.summary["message_count"]?.integer ?? 0) }
            return .object(["total": .integer(chats.count), "active_store": .integer(chats.count - archived),
                "archived": .integer(archived), "messages": .integer(messages),
                "by_source": .object(chats.isEmpty ? [:] : ["bighelp": .integer(chats.count)]),
                "openclaw_deletes_archived_only": .boolean(!scopes.contains("operator.admin"))])
        case (.get, "empty/count"): return .object(["count": .integer(blank.count)])
        case (.delete, "empty"): return .object(["ok": .boolean(true), "deleted": try await remove(blank)])
        case (.post, "bulk-delete"):
            guard let ids = request.body?["ids"]?.array?.compactMap(\.string), (1...500).contains(ids.count),
                  Set(ids).count == ids.count, ids.count == request.body?["ids"]?.array?.count else {
                throw WorkspaceClientError.invalidRequest
            }
            let chosen = try ids.map { id -> OpenClawSession in
                guard let chat = chats.first(where: { $0.id == id }) else { throw DirectHermesError.rpcRejected(code: 4001) }
                return chat
            }
            if let main = chosen.first(where: { $0.row["isMain"] == .boolean(true) }) {
                throw Self.kept("“\(Self.short(main.title))” is the bot's main chat and can't be deleted. Take it out of the selection")
            }
            return .object(["ok": .boolean(true), "deleted": try await remove(chosen)])
        case (.post, "prune"):
            // The page asks by age, with or without archived chats. Hermes' other filters (source,
            // cost, tool calls) have no reading in the Gateway's list: refuse them, never ignore one.
            let body = request.body ?? [:]
            guard Set(body.keys).isSubset(of: ["profile", "include_archived", "dry_run", "older_than_days"]),
                  let days = body["older_than_days"]?.number, days >= 1, let dry = body["dry_run"]?.boolean else {
                throw WorkspaceClientError.unavailable(.unsupportedOperation)
            }
            let cutoff = (Date().timeIntervalSince1970 - days * 86_400) * 1_000
            // Retain Main and legacy Bot Chats regardless of the last activity date.
            let old = chats.filter {
                mayGo($0) && (body["include_archived"] == .boolean(true) || $0.row["archived"] != .boolean(true))
                    && ($0.row["lastActivityAt"]?.number ?? $0.row["updatedAt"]?.number ?? .infinity) < cutoff
            }
            let targets = old.filter(idle).sorted { $0.id < $1.id }
            guard dry else { return .object(["ok": .boolean(true), "removed": try await remove(targets)]) }
            let times = targets.compactMap { $0.summary["last_active"]?.number }
            var result: Object = ["ok": .boolean(true), "removed": .integer(0), "matched": .integer(targets.count),
                "sessions": .array(targets.map { .object($0.summary) }), "skipped_open": .integer(old.count - targets.count)]
            result["oldest_last_active"] = times.min().map(JSON.number)
            result["newest_last_active"] = times.max().map(JSON.number)
            return .object(result)
        default: throw DirectHermesError.rpcRejected(code: -32601)
        }
    }

    func catalog(_ request: DirectHermesHTTPRequest) async throws -> JSON {
        var q = request.body ?? [:]
        for item in request.query { q[item.name] = item.value.map(JSON.string) }
        let profile = q["profile"]?.string ?? "default"
        let parts = request.path.split(separator: "/").map(String.init)
        let offset = max(0, Int(q["offset"]?.string ?? "") ?? 0)
        let limit = max(1, min(500, Int(q["limit"]?.string ?? "") ?? 100))
        if parts.count >= 3, ["stats", "empty", "bulk-delete", "prune"].contains(parts[2]) {
            return try await cleanup(request, route: parts.dropFirst(2).joined(separator: "/"), profile: profile)
        }
        if request.method == .get, parts.count == 2 || parts.last == "search" {
            // Hermes' total also counts the rows its list leaves out as hidden. Clean up chats
            // reads those one by one and checks them against it.
            var hidden = 0
            let rows = try await inventory(profile).filter { session in
                switch q["archived"]?.string {
                case "include": break
                case "only": if session.summary["archived"] != .boolean(true) { return false }
                // What the search and a plain list leave out is what someone put away.
                default: if session.isPutAway { return false }
                }
                if let prefix = q["cwd_prefix"]?.string, session.summary["cwd"]?.string?.hasPrefix(prefix) != true { return false }
                if session.hidden { hidden += 1 }
                return !session.hidden
            }.sorted { lhs, rhs in
                let date = q["order"]?.string == "created" ? "createdAt" : "updatedAt"
                return (lhs.row[date]?.number ?? 0) > (rhs.row[date]?.number ?? 0)
            }
            if parts.last == "search" {
                return try await search(rows, profile: profile, query: q["q"]?.string ?? "", limit: min(limit, 100))
            }
            let page = rows.dropFirst(offset).prefix(limit).map { JSON.object($0.summary) }
            return .object(["sessions": .array(page), "total": .integer(rows.count + hidden),
                            "offset": .integer(offset), "limit": .integer(limit)])
        }
        guard parts.count == 3 || parts.count == 4 else { throw DirectHermesError.rpcRejected(code: -32601) }
        if parts.count == 4, parts[3] == "messages", request.method == .get, sessions[parts[2]] == nil,
           workspace.scheduledRun(sessionID: parts[2], profile: profile) == nil {
            if helpers[parts[2]] == nil { _ = await endedHelper(parts[2], profile: profile) }
            if helpers[parts[2]] != nil {
                return try await subagentPage(parts[2], profile: profile, limit: limit, offset: offset)
            }
        }
        let session: OpenClawSession
        if request.method == .get, let run = workspace.scheduledRun(sessionID: parts[2], profile: profile) {
            if parts.count == 3 { return .object(run.row) }
            session = OpenClawSession(id: parts[2], profile: profile, key: run.key, row: run.row)
        } else {
            session = try await resolve(id: parts[2], profile: profile)
        }
        if parts.count == 3 {
            switch request.method {
            case .get: try await refresh(session); return .object(session.summary)
            case .patch, .delete: return try await edit(session, fields: q, delete: request.method == .delete)
            default: throw DirectHermesError.rpcRejected(code: -32601)
            }
        }
        guard request.method == .get else { throw DirectHermesError.rpcRejected(code: -32601) }
        switch parts[3] {
        case "messages":
            let order = q["order"]?.string ?? "oldest"
            let all = try await history(session, latest: order == "latest" ? min(offset, 50_000) + limit : nil)
            let start = min(offset, all.count)
            let end = min(start + limit, all.count)
            let rows = order == "latest" ? all[(all.count - end)..<(all.count - start)] : all[start..<end]
            return .object(["session_id": .string(session.id), "profile": .string(profile), "messages": .array(Array(rows)),
                "pagination": .object(["limit": .integer(limit), "order": .string(order),
                                       "offset": .integer(offset), "returned": .integer(rows.count)])])
        case "export":
            var result = session.summary
            result["messages"] = .array(try await history(session))
            return .object(result)
        default: throw DirectHermesError.rpcRejected(code: -32601)
        }
    }
}
