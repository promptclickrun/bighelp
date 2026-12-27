import Foundation

/// One verified checkout and one review scope. Only a companion index
/// snapshot can authorize a local write. Native snapshots are read-only.
struct OpenClawProjectGit {
    typealias JSON = BighelpJSONValue
    let status: JSON
    let review: JSON
    let branches: JSON
    let worktrees: JSON
    let token: String?
    let patches: [String: String]
}

extension OpenClawGateway {
    func projectGit(profile: String, id: String, root: String, branch: Bool,
                    index: (String) async throws -> Object?) async throws -> OpenClawProjectGit {
        let agent = try await workspace.agentID(profile)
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
        if methods.contains("worktrees.list"), scopes.contains("operator.admin") {
            let response = try await call("worktrees.list", [:])
            trees = try OpenClawWorkspace.rows(response.object?["worktrees"]).filter {
                $0["repoRoot"] == .string(primary) && $0["path"] != .string(primary)
            }
        }
        guard root.utf8.elementsEqual(primary.utf8) || trees.contains(where: {
            $0["path"]?.string?.utf8.elementsEqual(root.utf8) == true
        }) else { throw WorkspaceClientError.conflict }

        var refs: Object = [:]
        if methods.contains("worktrees.branches"), scopes.contains("operator.admin") {
            let value = try await call("worktrees.branches", ["repoRoot": .string(primary),
                                                               "includeRepositoryStatus": .boolean(true)])
            refs = value.object ?? [:]
        }
        let snapshot = try await index(root)
        let current = root == primary ? refs["headBranch"] : trees.first(where: { $0["path"] == .string(root) })?["branch"]
        var status = snapshot ?? [:]
        var review = status
        var patches: [String: String] = [:]
        if snapshot == nil || branch {
            guard methods.isSuperset(of: ["sessions.diff", "sessions.describe"]),
                  let session = try await inventory(profile).first(where: {
                      $0.summary["cwd"] == .string(root) &&
                          ($0.row["projectId"] == nil || $0.row["projectId"] == .string(physicalID))
                  }) else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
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
            guard !changes.isEmpty || diff["root"] != nil || diff["branch"] != nil else {
                // A pending baseline has no root, branch or files. It does
                // not establish a clean working tree.
                throw WorkspaceClientError.unavailable(.unsupportedOperation)
            }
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
        let worktrees = rows.map { row -> JSON in
            .object(["path": row["path"] ?? .null, "branch": row["branch"] ?? .null,
                     "detached": .boolean(row["branch"]?.string == nil),
                     "isMain": .boolean(row["path"] == .string(primary)), "locked": .boolean(false)])
        }
        return .init(status: .object(status), review: .object(review), branches: .object(["branches": .array(branches)]),
                     worktrees: .object(["worktrees": .array(worktrees)]), token: snapshot?["token"]?.string,
                     patches: patches)
    }
}
