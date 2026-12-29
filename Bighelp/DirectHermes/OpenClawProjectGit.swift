import Foundation

/// One verified checkout and one review scope. Only a companion index
/// snapshot can authorize a local write. Native snapshots are read-only.
struct OpenClawProjectGit: Equatable {
    typealias JSON = BighelpJSONValue
    let status: JSON
    let review: JSON
    let branches: JSON
    let worktrees: JSON
    let token: String?
    let patches: [String: String]
    let primary: String
    let canCreate: Bool
    let removable: [String: String]
    let publisher: Publisher?
    let previous: URL?
    let pending: Bool
    let hasReview: Bool
    /// Names no new worktree can take: a removed one keeps its name while the Gateway can restore it.
    var takenNames: Set<String> = []

    struct Publisher: Equatable {
        let agent: String
        let key: String
        let sessionID: String
        let expected: [String: JSON]
        let login: String
    }

    var push: [String: JSON]? {
        guard token != nil, let target = status.object?["push"]?.object,
              let repo = target["repository"]?.string,
              repo.wholeMatch(of: /[A-Za-z0-9_-]+\/[A-Za-z0-9_.-]+/) != nil,
              target["branch"]?.string != nil, target["branch"] == status.object?["branch"],
              target["head"]?.string?.wholeMatch(of: /[a-f0-9]{40,64}/) != nil else { return nil }
        return target
    }
}

extension OpenClawGateway {
    func projectGit(profile: String, id: String, root: String, branch: Bool,
                    index: (String) async throws -> Object?) async throws -> OpenClawProjectGit {
        let agent = try await workspace.agentID(profile)
        let projectState = try await projectSnapshot(agent)
        let registry = try await projectRecords(agent)
        let records = registry.filter { $0["id"] == .string(id) }
        guard records.count == 1, let registered = records.first?["repoRoot"]?.string,
              projectState.metadata(agent, id, registered)["archived"] == nil else {
            throw WorkspaceClientError.conflict
        }
        let links = projectState.linked(agent, id: id, root: registered, registry: registry)
        let selected = projectState.metadata(agent, id, registered)["primary"]
        let primary = selected.flatMap { links[$0] == nil ? nil : $0 } ?? registered
        let physicalID = links[primary] ?? id
        var trees: [Object] = []
        var takenNames = Set<String>()
        // Reading worktrees and branches needs write access only.
        if methods.contains("worktrees.list"), canWrite {
            let response = try await call("worktrees.list", [:])
            let known = try OpenClawWorkspace.rows(response.object?["worktrees"]).filter { $0["repoRoot"] == .string(primary) }
            takenNames = Set(known.compactMap { $0["name"]?.string })
            trees = known.filter { $0["path"] != .string(primary) && $0["removedAt"] == nil }
        }
        guard root.utf8.elementsEqual(primary.utf8) || trees.contains(where: {
            $0["path"]?.string?.utf8.elementsEqual(root.utf8) == true
        }) else { throw WorkspaceClientError.conflict }

        var refs: Object = [:]
        if methods.contains("worktrees.branches"), canWrite {
            // The first read of a repository can answer empty while the Gateway looks ("refreshing"). It
            // gives up after two seconds and says so, so these reads go on a little longer than that.
            for attempt in 0..<12 {
                if attempt > 0 { try await Task.sleep(for: branchesWait) }
                let value = try await call("worktrees.branches", ["repoRoot": .string(primary),
                                                                   "includeRepositoryStatus": .boolean(true)])
                refs = value.object ?? [:]
                guard refs["refreshing"] == .boolean(true), refs["branches"]?.array?.isEmpty != false else { break }
            }
        }
        let snapshot = try await index(root)
        let current = root == primary ? refs["headBranch"] : trees.first(where: { $0["path"] == .string(root) })?["branch"]
        var status = snapshot ?? [:]
        var review = status
        var patches: [String: String] = [:]
        // The Gateway makes a worktree by itself for any pairing with write access. No chat can start in it
        // there, and only an admin pairing removes it, so only that one is offered it.
        let canCreate = methods.isSuperset(of: ["worktrees.create", "worktrees.list"])
            && scopes.contains("operator.admin") && primary == root
        // A chat makes its own worktree (`place`), and reads this project first.
        let startsChats = methods.isSuperset(of: ["sessions.create", "worktrees.list"]) && canWrite && primary == root
        let canPublish = methods.isSuperset(of: ["sessions.github.options", "sessions.github.publish",
                                                   "sessions.github.status", "sessions.describe"])
        let needSession = canPublish || snapshot == nil || branch
        let session = needSession ? try await inventory(profile).first(where: {
            $0.summary["cwd"] == .string(root) &&
                ($0.row["projectId"] == nil || $0.row["projectId"] == .string(physicalID))
        }) : nil
        var hasReview = snapshot != nil && !branch
        if (snapshot == nil || branch), let session, methods.isSuperset(of: ["sessions.diff", "sessions.describe"]) {
            try await refresh(session)
            guard session.summary["cwd"] == .string(root) else { throw WorkspaceClientError.conflict }
            let result = try await call("sessions.diff", [
                "sessionKey": .string(session.key), "agentId": .string(agent),
                "scope": .string(branch ? "all" : "uncommitted")
            ])
            try await refresh(session)
            guard session.summary["cwd"] == .string(root), let diff = result.object,
                  diff["sessionKey"] == .string(session.key), diff["unavailableReason"] == nil,
                  diff["computing"] != .boolean(true), diff["truncated"] != .boolean(true),
                  diff["root"] == nil || diff["root"] == .string(root) else {
                throw WorkspaceClientError.conflict
            }
            let codes = ["added": "A", "modified": "M", "deleted": "D", "renamed": "R"]
            let changes = try OpenClawWorkspace.rows(diff["files"])
            hasReview = !changes.isEmpty || diff["root"] != nil || diff["branch"] != nil
            let files = try changes.map { row -> JSON in
                let path = try OpenClawWorkspace.required(row["path"])
                guard let code = codes[row["status"]?.string ?? ""],
                      let added = row["additions"]?.integer, let removed = row["deletions"]?.integer else {
                    throw WorkspaceClientError.invalidResponse
                }
                if row["truncated"] != .boolean(true), let patch = row["patch"]?.string { patches[path] = patch }
                return .object(["path": .string(path), "status": .string(code), "added": .integer(added),
                    "removed": .integer(removed), "staged": .boolean(false), "unstaged": .boolean(true),
                    "untracked": .boolean(row["untracked"]?.boolean == true), "conflicted": .boolean(false)])
            }
            review = ["files": .array(files)]
            review["base"] = diff["baseRef"]
            if snapshot == nil {
                let head = diff["branch"] ?? current
                status = ["files": .array(files), "changed": .integer(files.count),
                          "added": diff["additions"] ?? .null, "removed": diff["deletions"] ?? .null,
                          "branch": head ?? .null, "detached": .boolean(head?.string == nil),
                          "ahead": diff["aheadCount"] ?? .integer(0), "behind": .integer(0)]
            }
        }
        if !hasReview {
            guard !branch, canCreate || startsChats || !trees.isEmpty else {
                throw WorkspaceClientError.unavailable(.unsupportedOperation)
            }
            // A Gateway with no session baseline cannot establish clean state.
            // Keep worktree management accessible and flag the review unavailable.
            status = ["files": .array([]), "changed": .integer(0), "added": .integer(0), "removed": .integer(0),
                      "branch": current ?? .null, "detached": .boolean(current?.string == nil),
                      "ahead": .integer(0), "behind": .integer(0)]
            review = ["files": .array([])]
        }
        var publisher: OpenClawProjectGit.Publisher?
        var previous: URL?
        var pending = false
        if hasReview, canPublish, let session, !session.running,
           let options = try? await call("sessions.github.options",
                                         ["agentId": .string(agent), "sessionKey": .string(session.key)]).object,
           options["stale"] != .boolean(true) {
            let latest = options["latestShared"]?.object?["result"]?.object
            previous = Self.publishedURL(latest)
            pending = ["publishing", "requested"].contains(latest?["status"]?.string ?? "")
            if let account = options["shared"]?.object, let login = account["login"]?.string,
               login.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9-]{0,38}/) != nil,
               (account["accountId"]?.integer ?? 0) > 0,
               ["system-detected", "system-configured", "agent-override"].contains(account["source"]?.string ?? "") {
                publisher = .init(agent: agent, key: session.key, sessionID: session.id, expected: account, login: login)
            }
        }
        status["defaultBranch"] = refs["defaultBranch"]
        let head = status["branch"]
        let local = (snapshot?["branches"]?.array ?? []).compactMap(\.string)
        var names = Set<String>()
        var branches: [JSON] = []
        func addBranch(_ name: String, remote: Bool) {
            guard names.insert(name).inserted else { return }
            let row: Object = ["name": .string(name), "isDefault": .boolean(refs["defaultBranch"] == .string(name)),
                               "isRemote": .boolean(remote), "checkedOut": .boolean(head == .string(name))]
            branches.append(.object(row))
        }
        for name in local { addBranch(name, remote: false) }
        for ref in refs["branches"]?.array ?? [] {
            if let name = ref.object?["name"]?.string {
                addBranch(name, remote: ref.object?["kind"] == .string("remote"))
            }
        }
        let mainBranch = root == primary ? head : refs["headBranch"]
        let rows = [["path": JSON.string(primary), "branch": mainBranch ?? .null]] + trees
        var removable: [String: String] = [:]
        if methods.contains("worktrees.remove"), scopes.contains("operator.admin") {
            for row in trees where row["ownerKind"] == .string("manual") && row["gcProtection"] == nil {
                if let path = row["path"]?.string, path != root, let id = row["id"]?.string, !id.isEmpty {
                    removable[path] = id
                }
            }
        }
        let worktrees = rows.map { row -> JSON in
            let locked = row["path"] != .string(primary) && removable[row["path"]?.string ?? ""] == nil
            return .object(["path": row["path"] ?? .null, "branch": row["branch"] ?? .null,
                     "detached": .boolean(row["branch"]?.string == nil),
                     "isMain": .boolean(row["path"] == .string(primary)), "locked": .boolean(locked)])
        }
        return .init(status: .object(status), review: .object(review), branches: .object(["branches": .array(branches)]),
                     worktrees: .object(["worktrees": .array(worktrees)]), token: snapshot?["token"]?.string,
                     patches: patches, primary: primary, canCreate: canCreate, removable: removable,
                     publisher: publisher, previous: previous, pending: pending, hasReview: hasReview,
                     takenNames: takenNames)
    }
}

extension OpenClawGateway {
    static func publishedURL(_ receipt: Object?) -> URL? {
        guard let receipt, receipt["status"] == .string("published"),
              let raw = receipt["url"]?.string,
              let match = raw.wholeMatch(of: /https:\/\/github\.com\/([A-Za-z0-9_-]+\/[A-Za-z0-9_.-]+)\/pull\/[1-9][0-9]*/),
              receipt["repository"]?.string?.lowercased() == match.1.lowercased() else { return nil }
        return URL(string: raw)
    }

    /// Shared identity only. Gateway-owned personal confirmations are never
    /// accepted on behalf of the account owner. Reuse the request ID to poll.
    func publishDraft(_ git: OpenClawProjectGit, root: String, profile: String) async throws -> URL {
        guard let publisher = git.publisher, !git.pending, git.hasReview,
              let branch = git.status.object?["branch"]?.string else { throw WorkspaceClientError.conflict }
        let session = try await resolve(id: publisher.sessionID, profile: profile)
        try await refresh(session)
        guard !session.running, !admitting.contains(session.id), session.key == publisher.key,
              session.summary["cwd"] == .string(root) else { throw WorkspaceClientError.conflict }
        let context: Object = ["agentId": .string(publisher.agent), "sessionKey": .string(publisher.key)]
        var request = context
        request["idempotencyKey"] = .string(UUID().uuidString.lowercased())
        request["selection"] = .object(["source": .string("shared"), "expected": .object(publisher.expected)])
        request["draft"] = .boolean(true)
        request["title"] = .string(String("Changes from \(branch)".prefix(256)))
        request["body"] = .string("Submitted for review from Bighelp.")
        var receipt = try await call("sessions.github.publish", request).object
        guard let id = receipt?["requestId"]?.string, !id.isEmpty else { throw WorkspaceClientError.outcomeUnknown }
        for _ in 0..<20 {
            guard receipt?["requestId"] == .string(id) else { throw WorkspaceClientError.outcomeUnknown }
            if let url = Self.publishedURL(receipt) { return url }
            guard ["requested", "publishing"].contains(receipt?["status"]?.string ?? "") else {
                throw WorkspaceClientError.outcomeUnknown
            }
            try await Task.sleep(for: .milliseconds(750))
            var status = context
            status["requestId"] = .string(id)
            receipt = try await call("sessions.github.status", status).object?["result"]?.object
        }
        if receipt?["requestId"] == .string(id), let url = Self.publishedURL(receipt) { return url }
        throw WorkspaceClientError.outcomeUnknown
    }

    func changeWorktree(_ action: StockGitAction, git: OpenClawProjectGit) async throws {
        switch action {
        case .addWorktree(let name, let branch, let base):
            guard git.canCreate, name.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,63}/) != nil,
                  branch == "openclaw/" + name else { throw WorkspaceClientError.invalidRequest }
            var request: Object = ["repoRoot": .string(git.primary), "name": .string(name)]
            request["baseRef"] = base.map(JSON.string)
            let created = try await call("worktrees.create", request).object
            guard created?["repoRoot"] == .string(git.primary), created?["ownerKind"] == .string("manual"),
                  created?["branch"] == .string(branch), created?["name"] == .string(name),
                  created?["id"]?.string?.isEmpty == false else { throw WorkspaceClientError.outcomeUnknown }
        case .removeWorktree(let path, let force):
            guard scopes.contains("operator.admin"), !force, path != git.primary, let id = git.removable[path] else { throw WorkspaceClientError.conflict }
            let removed = try await call("worktrees.remove", ["id": .string(id), "ifLossless": .boolean(true)]).object
            guard removed?["removed"] == .boolean(true), removed?["snapshotError"] == nil else {
                throw WorkspaceClientError.outcomeUnknown
            }
        default: throw WorkspaceClientError.invalidRequest
        }
    }
}

/// A chat with a worktree of its own. OpenClaw removes one that went a week without use and keeps a copy for
/// 30 days. A message never brings it back: its run only fails.
extension OpenClawGateway {
    private var restoresWorktrees: Bool { methods.contains("worktrees.restore") && scopes.contains("operator.admin") }

    /// Before a message goes: brings the chat's worktree back where this pairing may, and refuses the message
    /// where it can't be, so that it stays with the person.
    func bringBackWorktree(of session: OpenClawSession) async throws {
        guard let tree = session.row["worktree"]?.object?["id"], !session.running,
              methods.contains("sessions.describe") else { return }
        // What a row that can't be read would have said, the run itself says (`worktreeGone`).
        try? await refresh(session)
        let kept: Bool
        switch session.row["worktreeState"]?.string {
        case "removed-snapshot": kept = true
        // Nothing is left of the bot's changes. A fresh checkout in their place would pass for them.
        case "removed-fresh", "unavailable": kept = false
        default: return
        }
        func refuse(_ words: String) -> DirectHermesError {
            .rpcRejected(code: 4030, message: HermesRefusalMessage(words, openClaw: true))
        }
        guard kept, restoresWorktrees else { throw refuse(worktreeGone(kept: kept)) }
        do {
            let reply = try await call("worktrees.restore", ["id": tree, "sessionKey": .string(session.key)])
            guard reply.object?["id"] == tree else { throw DirectHermesError.invalidResponse }
        } catch DirectHermesError.rpcRejected {
            throw refuse("This chat's worktree was removed and could not be brought back. Check the project's folder and "
                + "the free space on the computer, or start a new chat")
        } catch {
            // Slow, or the connection went. Nothing was sent, whatever became of the worktree.
            throw refuse("This chat's worktree is not back yet, so nothing was sent. Send it again in a moment")
        }
    }

    private func worktreeGone(kept: Bool) -> String {
        guard kept else {
            return "This chat's worktree was removed, and its changes can't be brought back. Start a new chat to go on "
                + "with the project"
        }
        return "This chat's worktree was removed. OpenClaw does that after a week without use, and keeps the changes "
            + "for 30 days. "
            + (restoresWorktrees ? "Send the message again, and Bighelp brings the worktree back first"
                : "Someone who manages this computer can open the chat in OpenClaw's Control UI and choose Restore "
                    + "workspace. A new chat works too")
    }

    /// A failed run's own account, in Bighelp's words when its worktree was gone: the Gateway's words send
    /// people to a control that Bighelp doesn't have.
    func account(of payload: Object, in session: OpenClawSession) -> Object {
        guard let said = payload["errorMessage"]?.string, said.contains(" worktree was removed. ") else { return payload }
        let kept = said.contains("Agents can't restore it") && session.row["worktreeState"] != .string("removed-fresh")
        return payload.merging(["errorMessage": .string(worktreeGone(kept: kept) + ".")]) { _, new in new }
    }
}
