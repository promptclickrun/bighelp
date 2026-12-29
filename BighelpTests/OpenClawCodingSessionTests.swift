import Foundation
import Testing
@testable import Bighelp

/// New chat with a project on an OpenClaw computer: the app's own coding store, launcher and session client
/// over the adapter. The Gateway's answers were recorded from OpenClaw 2026.12.22 with an ordinary pairing
/// (read, write, approvals, questions); folders are made-up paths. It takes a folder by path only from a
/// pairing with Manage this Gateway, and by its project from any, with or without a worktree of its own.
@MainActor
struct OpenClawCodingSessionTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    static let ordinary = ["operator.read", "operator.write", "operator.approvals", "operator.questions"]
    static let folder = "/home/sample/orchard"
    static let trees = "/home/sample/state/worktrees/8293b8b9caa3b9a0/"
    static let projects = #"{"projects":[{"id":"orchard","displayName":"Orchard","repoRoot":"/home/sample/orchard","source":"registered"},{"id":"workspace:main","displayName":"workspace","repoRoot":"/home/sample/workspace","source":"workspace","agentId":"main"},{"id":"workspace:helper","displayName":"workspace-helper","repoRoot":"/home/sample/workspace-helper","source":"workspace","agentId":"helper"}],"githubHost":"github.com","recents":[]}"#
    static let needsAdmin = #"{"code":"FORBIDDEN","message":"missing scope: operator.admin","details":{"code":"MISSING_SCOPE","missingScope":"operator.admin","requiredScopes":["operator.admin"]}}"#
    static let nameInUse = #"{"code":"UNAVAILABLE","message":"worktree name is already in use by manual: fix-pears; choose an unused name, or omit it to generate one."}"#
    /// Two worktrees and one that was removed: the Gateway keeps a removed one's name.
    static let worktrees = #"""
    {"worktrees":[{"id":"f6d900d0-2b02-4f05-b939-28462401f4bf","name":"add-plums","repoFingerprint":"8293b8b9caa3b9a0","repoRoot":"/home/sample/orchard","path":"/home/sample/state/worktrees/8293b8b9caa3b9a0/add-plums","branch":"openclaw/add-plums","baseRef":"HEAD","ownerKind":"session","ownerId":"agent:main:bighelp:d7cdb033-e939-4c98-9e0d-fdb6577c3aca","snapshotRef":"refs/openclaw/snapshots/clean-v1/f6d900d0-2b02-4f05-b939-28462401f4bf","createdAt":1798519732515,"lastActiveAt":1798519732515,"removedAt":1798519768433,"runEndCleanup":{"outcome":"removed-lossless","at":1798519759223}},{"id":"f46a3d74-6972-4161-9713-7b0bdec50c45","name":"fix-pears","repoFingerprint":"8293b8b9caa3b9a0","repoRoot":"/home/sample/orchard","path":"/home/sample/state/worktrees/8293b8b9caa3b9a0/fix-pears","branch":"openclaw/fix-pears","baseRef":"HEAD","ownerKind":"manual","createdAt":1798519457073,"lastActiveAt":1798519457073}]}
    """#
    /// The first read of a repository's branches, and the next one a moment later.
    nonisolated static let looking = #"{"branches":[],"refreshing":true}"#
    /// Every read while the Gateway's own two seconds of looking run out, and what it says for the next five.
    nonisolated static let unread = #"{"branches":[],"repositoryStatus":"unavailable","branchesUnavailable":true}"#
    static let goneBase = #"{"code":"INVALID_REQUEST","message":"Worktree base ref does not resolve to a commit. Choose a local or remote branch and retry. | git rev-parse --verify failed (exit code 128):\nfatal: Needed a single revision"}"#
    static let branches = #"{"branches":[{"name":"main","kind":"local"},{"name":"openclaw/fix-pears","kind":"local"},{"name":"pears","kind":"local"}],"headBranch":"main","repositoryStatus":"git"}"#

    /// A Gateway with one registered project. It answers `sessions.create` the way the real one did: a folder
    /// by path is refused without management, and one asked for by project is echoed in the chat's entry.
    private func gateway(scopes: [String] = ordinary, clones: Bool = false, refusal: String? = nil,
                         trees: String = worktrees, always read: String? = nil) throws -> OpenClawScriptedGateway {
        let scripted = try OpenClawScriptedGateway(methods: [
            "sessions.create", "sessions.describe", "chat.send", "projects.list", "worktrees.list", "worktrees.create",
            "worktrees.branches", "worktrees.remove"
        ], scopes: scopes)
        var asked = 0
        scripted.answer = { [unowned scripted] method, params in
            switch method {
            case "projects.list": return try OpenClawScriptedGateway.json(Self.projects)
            case "worktrees.list": return try OpenClawScriptedGateway.json(trees)
            case "worktrees.branches":
                asked += 1
                return try OpenClawScriptedGateway.json(read ?? (asked == 1 ? Self.looking : Self.branches))
            case "sessions.list": return .object(["sessions": .array([]), "hasMore": .boolean(false), "nextOffset": .null])
            case "sessions.create":
                if params["cwd"] != nil, !scopes.contains("operator.admin") { throw try scripted.refusal(Self.needsAdmin) }
                if let refusal { throw try scripted.refusal(refusal) }
                let id = "96324566-3aaf-45ad-bc77-d5f97163ebd9"
                var entry: Object = ["sessionId": .string(id), "createdVia": .string("operator"), "chatType": .string("direct"),
                                     "updatedAt": .integer(1_798_519_456_400), "createdAt": .integer(1_798_519_456_401)]
                entry["displayName"] = params["displayName"]
                entry["projectId"] = params["projectId"]
                var place = params["cwd"]?.string ?? (params["projectId"] == .string("orchard") ? Self.folder : nil)
                // A project OpenClaw cloned starts every chat in a worktree, asked for or not.
                if params["worktree"] == .boolean(true) || clones, let root = place {
                    let name = params["worktreeName"]?.string ?? "brisk-lobster-3f9a1c"
                    place = Self.trees + name
                    entry["worktree"] = .object(["id": .string("2d033d14-5355-44be-90e8-9afc770059fa"),
                        "branch": .string("openclaw/" + name), "repoRoot": .string(root), "canonicalWorkspaceDir": .string(root)])
                }
                entry["spawnedCwd"] = place.map(JSON.string)
                entry["sessionRoot"] = .string(place ?? "/home/sample/workspace")
                return .object(["ok": .boolean(true), "key": params["key"] ?? .null, "sessionId": .string(id),
                                "entry": .object(entry), "runStarted": .boolean(false),
                                "resolved": .object(["modelProvider": .string("fake"), "model": .string("fake-model")])])
            default: throw DirectHermesError.invalidResponse
            }
        }
        return scripted
    }

    private func catalog(_ scripted: OpenClawScriptedGateway, folder: String? = nil) throws -> DirectHermesSessionCatalogClient {
        let host = try OpenClawAdaptedHost(scripted)
        let owner = host.owner
        let workspace = DirectHermesWorkspaceClient(rpc: host, http: host, owner: owner, capabilities: .init(owner: owner),
                                                    currentOwner: { owner })
        return DirectHermesSessionCatalogClient(workspace: workspace, owner: owner, currentOwner: { owner },
                                                selectedFolderPath: { _ in folder }, onCreationStateChange: { _ in })
    }

    private func creates(_ scripted: OpenClawScriptedGateway) -> [Object] {
        scripted.calls.filter { $0.method == "sessions.create" }.map(\.params)
    }

    /// The coding store with the project picked, over `scripted`.
    private func store(_ scripted: OpenClawScriptedGateway, manages: Bool = false) async throws -> (CodeHomeStore, OpenClawCodeStarter) {
        let starter = OpenClawCodeStarter(catalog: try catalog(scripted))
        let git = OpenClawCodeGit(gateway: scripted.gateway, manages: manages)
        let suite = "OpenClawCodingSessionTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let store = CodeHomeStore(scopeID: "openclaw", agentID: "default", source: OrchardProjects(), git: { git },
                                  starter: starter, defaults: defaults)
        await store.load()
        return (store, starter)
    }

    private func settle(_ store: CodeHomeStore) async throws {
        for _ in 0..<200 where store.launches.contains(where: { !$0.step.isFailed && !$0.step.needsRecovery }) {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: A folder

    @Test func aChatInAProjectIsPlacedByTheProjectOnAnOrdinaryPairing() async throws {
        let scripted = try gateway()
        // A bot's selected project, for any new chat, and Local for a coding session take the same way.
        let client = try catalog(scripted, folder: Self.folder)
        let chat = try await client.create(kind: .direct, agentIDs: ["default"])
        #expect(client.folder(for: chat.id) == Self.folder)
        let request = try #require(creates(scripted).first)
        #expect(creates(scripted).count == 1)
        #expect(request["projectId"] == .string("orchard") && request["cwd"] == nil && request["worktree"] == nil)
    }

    @Test func anOrdinaryPairingPicksABotsActiveProjectAndChangesNone() async throws {
        let scripted = try gateway()
        let picked = try await scripted.gateway.rpc("projects.set_active", ["profile": .string("default"), "id": .string("orchard")])
        #expect(picked.object?["active_id"] == .string("orchard"))
        #expect(try await scripted.gateway.rpc("projects.list", ["profile": .string("default")]).object?["active_id"] == .string("orchard"))
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            try await scripted.gateway.rpc("projects.update", ["profile": .string("default"), "id": .string("orchard"), "name": .string("Shed")])
        }
        #expect(Set(scripted.methods) == ["projects.list"])
    }

    @Test func aManagementPairingStillNamesTheFolder() async throws {
        let scripted = try gateway(scopes: Self.ordinary + ["operator.admin"])
        _ = try await catalog(scripted, folder: "/home/sample/loose").create(kind: .direct, agentIDs: ["default"])
        #expect(creates(scripted).map { $0["cwd"] } == [.string("/home/sample/loose")])
        #expect(creates(scripted).first?["projectId"] == nil)
    }

    @Test func aFolderThatIsNoProjectIsRefusedInPlainWords() async throws {
        let scripted = try gateway()
        let client = try catalog(scripted, folder: "/home/sample/loose")
        let refused = await #expect(throws: WorkspaceClientError.self) {
            try await client.create(kind: .direct, agentIDs: ["default"])
        }
        #expect(refused?.errorDescription == "OpenClaw said: This folder is not in a project, so a chat in it needs "
            + "this computer added with Manage this Gateway on")
        #expect(creates(scripted).count == 1)
    }

    @Test func aProjectOpenClawClonedStartsItsChatInAWorktree() async throws {
        let scripted = try gateway(clones: true)
        let client = try catalog(scripted, folder: Self.folder)
        let chat = try await client.create(kind: .direct, agentIDs: ["default"])
        #expect(client.folder(for: chat.id) == Self.trees + "brisk-lobster-3f9a1c")
        // Not taken for a chat in the wrong folder, which made a second one without the project.
        #expect(creates(scripted).count == 1)
    }

    // MARK: A worktree

    @Test func aNewWorktreeIsMadeWithItsChatInOneRequest() async throws {
        let scripted = try gateway()
        let (store, starter) = try await store(scripted)
        #expect(store.git?.branches.map(\.name) == ["main", "openclaw/fix-pears", "pears"])
        #expect(store.suggestedBranch(for: "Fix the pears") == "openclaw/fix-pears-2")
        store.branch = "pears"
        #expect(store.send("Fix the pears"))
        try await settle(store)
        #expect(store.launches.isEmpty)
        let session = try #require(store.sessions.first)
        #expect(session.folder == Self.trees + "fix-pears-2" && session.branch == "openclaw/fix-pears-2")
        #expect(starter.sent.map(\.message) == ["Fix the pears"])
        let request = try #require(creates(scripted).first)
        #expect(request["projectId"] == .string("orchard") && request["cwd"] == nil)
        #expect(request["worktree"] == .boolean(true) && request["worktreeName"] == .string("fix-pears-2"))
        #expect(request["worktreeBaseRef"] == .string("pears"))
        // Made before its chat, a worktree belongs to nobody, and a chat in it needs management.
        #expect(!scripted.methods.contains("worktrees.create"))
    }

    @Test func aRefusedWorktreeKeepsTheMessageAndTriesTheSameChatAgain() async throws {
        let scripted = try gateway(refusal: Self.nameInUse)
        let (store, starter) = try await store(scripted)
        #expect(store.send("Tidy the shed"))
        try await settle(store)
        let launch = try #require(store.launches.first)
        #expect(launch.step == .failed("OpenClaw said: worktree name is already in use by manual: fix-pears; choose an "
            + "unused name, or omit it to generate one."))
        #expect(launch.job.message == "Tidy the shed" && launch.destination?.branch == "openclaw/tidy-shed")
        #expect(store.sessions.isEmpty && starter.sent.isEmpty)
        store.retry(launch)
        try await settle(store)
        let asked = creates(scripted)
        #expect(asked.count == 2 && asked[0] == asked[1])
        #expect(!scripted.methods.contains("worktrees.create"))
    }

    @Test func yoloWithoutManagementIsRefusedBeforeAnythingIsMade() async throws {
        let scripted = try gateway()
        let (store, starter) = try await store(scripted)
        #expect(store.refusal(of: .yolo) == "Needs this computer added with Manage this Gateway on.")
        #expect(store.refusal(of: .plan) == nil)
        store.mode = .yolo
        #expect(store.send("Fix the pears"))
        try await settle(store)
        #expect(store.launches.first?.step == .failed(
            "YOLO needs this computer added with Manage this Gateway on, so nothing was started."))
        #expect(creates(scripted).isEmpty && starter.sent.isEmpty)
        let (managed, _) = try await self.store(try gateway(scopes: Self.ordinary + ["operator.admin"]), manages: true)
        #expect(managed.refusal(of: .yolo) == nil)
    }

    @Test func localStaysOnTheBranchTheFolderHas() async throws {
        let scripted = try gateway()
        let (store, _) = try await store(scripted)
        store.placement = .local
        #expect(store.git?.branches.filter(store.isOutOfReach).map(\.name) == ["openclaw/fix-pears", "pears"])
        #expect(store.send("Fix the pears"))
        try await settle(store)
        #expect(store.sessions.map(\.folder) == [Self.folder] && store.sessions.map(\.branch) == ["main"])
        store.branch = "pears"
        #expect(store.send("Fix the pears"))
        try await settle(store)
        #expect(store.launches.first?.step == .failed("This computer can't switch the project to pears from here, so "
            + "nothing was started. Use a new worktree, or the branch the project is on."))
        #expect(creates(scripted).count == 1)
    }

    /// A Gateway that has just started, or is slow, has no branches to list yet. The pick is saved across
    /// launches, so it can go out before the list is there: the worktree started from the default branch.
    @Test(arguments: [looking, unread])
    func aPickedBranchIsKeptWhileTheListIsNotThere(read: String) async throws {
        let scripted = try gateway(always: read)
        let (store, starter) = try await store(scripted)
        #expect(store.git?.branches.isEmpty == true)
        store.branch = "pears"
        #expect(store.send("Fix the pears"))
        try await settle(store)
        #expect(store.launches.isEmpty && starter.sent.map(\.message) == ["Fix the pears"])
        #expect(creates(scripted).map { $0["worktreeBaseRef"] } == [.string("pears")])
    }

    @Test func aPickedBranchThatIsGoneIsRefusedInPlainWords() async throws {
        let scripted = try gateway(refusal: Self.goneBase)
        let (store, starter) = try await store(scripted)
        store.branch = "cherries"
        #expect(store.send("Fix the pears"))
        try await settle(store)
        #expect(store.launches.first?.step == .failed("OpenClaw said: The branch cherries is not in this project on the "
            + "computer. Pick another branch"))
        #expect(store.launches.first?.job.message == "Fix the pears")
        #expect(creates(scripted).map { $0["worktreeBaseRef"] } == [.string("cherries")] && starter.sent.isEmpty)
    }

    @Test(arguments: [looking, unread])
    func localSaysTheBranchesCouldNotBeRead(read: String) async throws {
        let scripted = try gateway(always: read)
        let (store, _) = try await store(scripted)
        store.placement = .local
        store.branch = "main"
        #expect(store.send("Fix the pears"))
        try await settle(store)
        // Nobody knows which branch the folder has: it may be this one.
        #expect(store.launches.first?.step == .failed("This computer couldn't read the project's branches just now, so "
            + "nothing was started. Try again in a moment."))
        #expect(creates(scripted).isEmpty)
        // With no branch picked, the folder's own is the one that was asked for.
        store.branch = nil
        #expect(store.send("Fix the pears"))
        try await settle(store)
        #expect(creates(scripted).count == 1 && store.sessions.map(\.folder) == [Self.folder])
    }

    @Test func theBranchListIsWaitedForLongerThanTheGatewayLooks() async throws {
        let scripted = try gateway(always: Self.looking)
        let usual = scripted.gateway.branchesWait
        scripted.gateway.branchesWait = .milliseconds(1)
        _ = try await scripted.gateway.projectGit(profile: "default", id: "orchard", root: Self.folder, branch: false) { _ in nil }
        let waits = scripted.methods.filter { $0 == "worktrees.branches" }.count - 1
        #expect(usual * waits > .seconds(2) && usual * waits < .seconds(4))
    }

    @Test func aWorktreeTakesANameTheGatewayHasFree() async throws {
        let scripted = try gateway()
        let snapshot = try await OpenClawCodeGit(gateway: scripted.gateway, manages: false).snapshot(
            for: .init(profileID: "default", projectID: "orchard", cwd: Self.folder, projectName: "Orchard"), scope: .uncommitted)
        // A removed worktree keeps its name, and a branch without a worktree has one too.
        #expect(CodeBranchName.openClawName(for: "code/add-plums", in: snapshot) == "add-plums-2")
        #expect(CodeBranchName.openClawName(for: "code/fix-pears", in: snapshot) == "fix-pears-2")
        #expect(CodeBranchName.openClawName(for: "fix-pears", in: snapshot, isChosen: true) == nil)
        #expect(CodeBranchName.openClawName(for: "feature/New_Pears.v2", in: snapshot, isChosen: true) == "new-pears-v2")
        #expect(CodeBranchName.openClawName(for: "_", in: snapshot) == "session")
        #expect(CodeBranchName.openClawName(for: String(repeating: "a", count: 90), in: snapshot)?.count == 60)
    }

    @Test func aLostAnswerFindsTheChatByItsWorktree() {
        let asked = CodeLaunchDestination(folder: Self.folder, branch: "openclaw/fix-pears-2", placement: .newWorktree)
        #expect(asked.holds(Self.trees + "fix-pears-2"))
        #expect(!asked.holds(Self.folder) && !asked.holds(Self.trees + "fix-pears") && !asked.holds(nil))
        let hermes = CodeLaunchDestination(folder: Self.folder + "/.worktrees/fix-pears", branch: "code/fix-pears", placement: .newWorktree)
        #expect(hermes.holds(Self.folder + "/.worktrees/fix-pears") && !hermes.holds("/elsewhere/fix-pears"))
    }

    @Test func anOrdinaryPairingReadsBranchesAndRemovesNoWorktree() async throws {
        let scripted = try gateway()
        scripted.gateway.branchesWait = .milliseconds(1)
        let git = try await scripted.gateway.projectGit(profile: "default", id: "orchard", root: Self.folder, branch: false) { _ in nil }
        #expect(git.removable.isEmpty && git.takenNames == ["add-plums", "fix-pears"])
        #expect(git.worktrees.object?["worktrees"]?.array?.count == 2)
        #expect(git.status.object?["branch"] == .string("main"))
        #expect(scripted.methods.filter { $0 == "worktrees.branches" }.count == 2)
        await #expect(throws: WorkspaceClientError.conflict) {
            try await scripted.gateway.changeWorktree(.removeWorktree(path: Self.trees + "fix-pears", force: false), git: git)
        }
        #expect(!scripted.methods.contains("worktrees.remove"))
    }

    /// Made by itself, a worktree belongs to nobody: on an ordinary pairing no chat can start in it and
    /// nothing in Bighelp can remove it. Only its chat makes one there (`aNewWorktreeIsMadeWithItsChatInOneRequest`).
    @Test func onlyAManagementPairingAddsAWorktreeByItself() async throws {
        let none = #"{"worktrees":[]}"#
        let add = StockGitAction.addWorktree(name: "by-hand", branch: "openclaw/by-hand", base: nil)
        let scripted = try gateway(trees: none)
        scripted.gateway.branchesWait = .milliseconds(1)
        // The project still reads with no worktree and no review: a coding session starts from this.
        let git = try await scripted.gateway.projectGit(profile: "default", id: "orchard", root: Self.folder, branch: false) { _ in nil }
        #expect(!git.canCreate && !git.hasReview && git.status.object?["branch"] == .string("main"))
        await #expect(throws: WorkspaceClientError.self) { try await scripted.gateway.changeWorktree(add, git: git) }
        #expect(!scripted.methods.contains("worktrees.create"))
        let managed = try gateway(scopes: Self.ordinary + ["operator.admin"], trees: none)
        managed.gateway.branchesWait = .milliseconds(1)
        #expect(try await managed.gateway.projectGit(profile: "default", id: "orchard", root: Self.folder,
                                                     branch: false) { _ in nil }.canCreate)
        let reader = try gateway(scopes: ["operator.read"], trees: none)
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            _ = try await reader.gateway.projectGit(profile: "default", id: "orchard", root: Self.folder, branch: false) { _ in nil }
        }
    }
}

/// `CodeChatSessionStarter` without the chat list and chat screen around it: the same create, and what was sent.
@MainActor
private final class OpenClawCodeStarter: CodeSessionStarting {
    let catalog: DirectHermesSessionCatalogClient
    private(set) var sent: [(message: String, sessionID: String)] = []

    init(catalog: DirectHermesSessionCatalogClient) { self.catalog = catalog }

    func startSession(agentID: String, folder: String, title: String, runtime: CodeRuntimeChoice,
                      creationID: UUID) async throws -> String {
        try await catalog.createSession(agentID: agentID, folder: folder, title: title, runtime: .init(),
                                        creationID: creationID).id
    }

    func startSession(agentID: String, projectFolder: String, worktree: SessionStartWorktree, title: String,
                      runtime: CodeRuntimeChoice, creationID: UUID) async throws -> (id: String, folder: String) {
        let record = try await catalog.createSession(agentID: agentID, folder: projectFolder, title: title,
                                                     runtime: .init(worktree: worktree), creationID: creationID)
        return (record.id, try #require(catalog.folder(for: record.id)))
    }

    func apply(_ mode: CodeSessionMode, toSession sessionID: String, agentID: String) async throws {}

    func send(_ message: String, toSession sessionID: String, submissionID: UUID) async throws {
        sent.append((message, sessionID))
    }
}

@MainActor
private final class OrchardProjects: CodeProjectSource {
    func load(agentID: String) async throws -> (projects: [CodeProject], found: [CodeFoundFolder]) {
        ([CodeProject(id: "orchard", name: "Orchard", folder: OpenClawCodingSessionTests.folder)], [])
    }

    func addProject(_ folder: CodeFoundFolder, agentID: String) async throws -> String {
        throw WorkspaceClientError.invalidRequest
    }
}

/// The snapshot `DirectHermesStockGitClient` makes of a project on an OpenClaw computer without the plugin's
/// Git service, from the adapter's own reading of the recorded Gateway.
@MainActor
private final class OpenClawCodeGit: StockGitManaging {
    private let gateway: OpenClawGateway
    private let manages: Bool

    init(gateway: OpenClawGateway, manages: Bool) {
        self.gateway = gateway
        self.manages = manages
    }

    func snapshot(for target: StockGitProjectTarget, scope: StockGitReviewScope) async throws -> StockGitSnapshot {
        gateway.branchesWait = .milliseconds(1)
        let git = try await gateway.projectGit(profile: target.profileID, id: target.projectID, root: target.cwd,
                                               branch: false) { _ in nil }
        let branches = (git.branches.object?["branches"]?.array ?? []).compactMap(\.object).map {
            StockGitBranch(name: $0["name"]?.string ?? "", isCheckedOut: $0["checkedOut"] == .boolean(true), isDefault: false,
                           isRemote: false, worktreePath: nil)
        }
        var snapshot = StockGitSnapshot(
            target: target,
            status: .init(branch: git.status.object?["branch"]?.string, defaultBranch: nil, isDetached: false, ahead: 0,
                          behind: 0, changed: 0, added: 0, removed: 0, files: [], token: ""),
            review: .init(scope: scope, base: nil, files: []), branches: branches, baseBranches: branches, worktrees: [],
            githubAuthentication: .init(isAvailable: false, isAuthenticated: false),
            ship: .init(isGitHubCLIReady: false, currentPullRequest: nil), pullRequests: [],
            commitContext: .init(diff: "", recentSubjects: []), verification: nil, facts: nil)
        snapshot.openClawAccess = .read
        snapshot.openClawWorktreeNames = git.takenNames
        snapshot.openClawManages = manages
        return snapshot
    }

    func diff(for target: StockGitProjectTarget, file: String, scope: StockGitReviewScope,
              staged: Bool) async throws -> StockGitDiff { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
    func fileDiffAgainstHead(for target: StockGitProjectTarget, file: String) async throws -> StockGitDiff {
        throw WorkspaceClientError.unavailable(.unsupportedOperation)
    }
    func prepare(_ action: StockGitAction, target: StockGitProjectTarget) throws -> StockGitPreparedAction {
        throw WorkspaceClientError.unavailable(.unsupportedOperation)
    }
    func execute(_ prepared: StockGitPreparedAction, confirmationToken: String) async throws -> StockGitActionResult {
        throw WorkspaceClientError.unavailable(.unsupportedOperation)
    }
}
