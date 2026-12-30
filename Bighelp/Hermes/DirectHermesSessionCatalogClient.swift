import Foundation
import Observation

enum DirectHermesActiveSessionStatus: String, CaseIterable, Sendable {
    case idle, starting, waiting, working, streaming, resuming

    var hasActiveWork: Bool { self != .idle }
}

struct DirectHermesActiveSessionItem: Equatable, Sendable {
    let runtimeID: String
    let sessionKey: String
    let title: String
    let preview: String
    let startedAt: Date
    let lastActive: Date
    let messageCount: Int
    let model: String
    let status: DirectHermesActiveSessionStatus
    let current: Bool
}

struct DirectHermesActiveSessionMapping: Equatable, Sendable {
    let owner: WorkspaceOwner
    let visibleID: String
    let profileID: String
    let runtimeID: String
    let sessionKey: String
}

enum DirectHermesActiveSessionsDecoder {
    private static let resultFields: Set<String> = ["sessions"]
    private static let itemFields: Set<String> = [
        "id", "session_key", "title", "preview", "started_at", "last_active",
        "message_count", "model", "status", "current",
    ]

    static func decode(
        _ response: [String: BighelpJSONValue]
    ) throws -> [DirectHermesActiveSessionItem] {
        guard Set(response.keys) == resultFields,
              let values = response["sessions"]?.array,
              values.count <= DirectHermesSessionValidation.maximumSessions else {
            throw WorkspaceClientError.invalidResponse
        }
        var runtimeIDs = Set<String>()
        return try values.map { value in
            guard let row = value.object, Set(row.keys) == itemFields else {
                throw WorkspaceClientError.invalidResponse
            }
            let runtimeID = try DirectHermesSessionValidation.string(row["id"])
            let sessionKey = try DirectHermesSessionValidation.string(row["session_key"])
            guard runtimeIDs.insert(DirectHermesSessionIdentity.key(runtimeID)).inserted,
                  let titleValue = row["title"]?.string,
                  let previewValue = row["preview"]?.string,
                  let modelValue = row["model"]?.string,
                  let startedAt = try DirectHermesSessionValidation.date(row["started_at"]),
                  let lastActive = try DirectHermesSessionValidation.date(row["last_active"]),
                  let messageCount = row["message_count"]?.integer,
                  (0...DirectHermesSessionValidation.maximumHistoryRows).contains(messageCount),
                  let statusValue = row["status"]?.string,
                  let status = DirectHermesActiveSessionStatus(rawValue: statusValue),
                  let current = row["current"]?.boolean else {
                throw WorkspaceClientError.invalidResponse
            }
            return DirectHermesActiveSessionItem(
                runtimeID: runtimeID,
                sessionKey: sessionKey,
                title: try DirectHermesSessionValidation.text(titleValue, maximum: 4_096),
                preview: HermesUserMessageDisplay.preview(
                    try DirectHermesSessionValidation.text(previewValue, maximum: 64 * 1_024)
                ),
                startedAt: startedAt,
                lastActive: lastActive,
                messageCount: messageCount,
                model: try DirectHermesSessionValidation.text(modelValue, maximum: 512),
                status: status,
                current: current
            )
        }
    }
}

@MainActor
final class DirectHermesSessionCatalogClient: SessionCatalogClient {
    typealias SelectedFolderPath = @MainActor (String) async throws -> String?
    typealias CreationStateChange = @MainActor (DirectHermesSessionCreationState) throws -> Void

    private struct Registry {
        let id: String
        let resolvedID: String?
        let startedAt: Date?
        let lastActive: Date?
        let preview: String
        let messageCount: Int?
        let liveMessageCount: Int?
        let source: String?

        init(
            id: String,
            resolvedID: String?,
            startedAt: Date? = nil,
            lastActive: Date? = nil,
            preview: String = "",
            messageCount: Int? = nil,
            liveMessageCount: Int? = nil,
            source: String? = nil
        ) {
            self.id = id
            self.resolvedID = resolvedID
            self.startedAt = startedAt
            self.lastActive = lastActive
            self.preview = preview
            self.messageCount = messageCount
            self.liveMessageCount = liveMessageCount
            self.source = source
        }

        var visibleMessageCount: Int? {
            switch (messageCount, liveMessageCount) {
            case let (saved?, live?): max(saved, live)
            case let (saved?, nil): saved
            case let (nil, live?): live
            case (nil, nil): nil
            }
        }

        var effectiveUpdatedAt: Date? { lastActive ?? startedAt }
    }
    private struct Profile {
        let id: String
        let displayName: String
        let canonical: Registry?
    }
    private struct ProjectAssociation {
        let id: String
        let name: String
    }
    /// Evidence is distinct from a REST row, restored draft, or live status.
    /// It is never persisted across workspace/connection ownership boundaries.
    struct RuntimeOwnership {
        let revision = UUID()
        let runtimeID: String
        let sessionKey: String
        let profileID: String
        let epoch: String?
        let isReceipt: Bool
    }
    private struct OwnedActiveSession {
        let item: DirectHermesActiveSessionItem
        let ownership: RuntimeOwnership
    }
    struct Binding {
        var coordinate: WorkspaceSessionCoordinate
        let anchorID: String
        var record: SessionRecord
        var durability: DirectHermesSessionDurability
        var cwd: String?
        var canonicalRegistryID: String?
        var catalog: DirectHermesCatalogCoordinate? = nil
        var runtimeSessionKey: String? = nil
        var isLiveDiscoveryOnly = false
        var ownership: RuntimeOwnership? = nil
    }
    private struct HistoryWindow {
        let storedID: String
        let rows: [DirectHermesHistoryRow]
        let nextOffset: Int?
    }
    private struct HistoryPage {
        let storedID: String
        let rows: [DirectHermesHistoryRow]
        let returned: Int
        let limit: Int
    }

    private let workspace: any WorkspaceOperationPerforming
    /// An older Hermes connection may have a provider named "openclaw".
    /// The selected transport owns the decision when one is available.
    private var usesOpenClaw: Bool {
        (workspace as? DirectHermesWorkspaceClient)?.usesOpenClaw ?? owner.isOpenClaw
    }
    private let owner: WorkspaceOwner
    private let currentOwner: @MainActor () -> WorkspaceOwner?
    private let selectedFolderPath: SelectedFolderPath?
    private let onCreationStateChange: CreationStateChange?
    private let now: @MainActor () -> Date
    private let listsScheduledRuns: @MainActor () -> Bool
    private let listsKanbanWorkers: @MainActor () -> Bool
    private var retired = false
    private var profiles: [String: Profile] = [:]
    private var bindings: [String: Binding] = [:]
    @Observable final class CoordinateAvailability {
        private(set) var revision = 0
        func changed() { revision &+= 1 }
    }
    private let coordinateAvailability = CoordinateAvailability()
    private var bindingsVersion = 0
    private var anchorIndexCache: (version: Int, index: BindingAnchorIndex)?
    private var canonicalIDs: [String: Registry] = [:]
    private var creations: [String: DirectHermesSessionCreationState] = [:]
    private var creatingProfiles: Set<String> = []
    /// Agents whose "Bot Chat" title a hidden chat holds; asked once per connection.
    private var canonicalTitleTaken: Set<String> = []
    private var hydrationTokens: [String: UUID] = [:]
    private var historyWindows: [String: HistoryWindow] = [:]
    private var historyCacheOrder: [String] = []
    private var historyCacheBytes: [String: Int] = [:]
    private var listToken: UUID?
    private var replayEpoch: String?
    private var ownershipRevision = UUID()
    /// Chats archived here. Hermes keeps a chat you had open running for a
    /// while after, and live discovery must not bring it back. Hermes listing
    /// it again (unarchived elsewhere) clears it.
    private var archivedKeys: Set<String> = []
    private struct StaleOwnershipDiscovery: Error {}
    private(set) var historyProjections: [String: DirectHermesHistoryProjection] = [:]

    init(
        workspace: any WorkspaceOperationPerforming,
        owner: WorkspaceOwner,
        currentOwner: @escaping @MainActor () -> WorkspaceOwner?,
        selectedFolderPath: SelectedFolderPath? = nil,
        onCreationStateChange: CreationStateChange? = nil,
        now: @escaping @MainActor () -> Date = Date.init,
        listsScheduledRuns: @escaping @MainActor () -> Bool = { false },
        listsKanbanWorkers: @escaping @MainActor () -> Bool = { false }
    ) {
        self.listsScheduledRuns = listsScheduledRuns
        self.listsKanbanWorkers = listsKanbanWorkers
        self.workspace = workspace
        self.owner = owner
        self.currentOwner = currentOwner
        self.selectedFolderPath = selectedFolderPath
        self.onCreationStateChange = onCreationStateChange
        self.now = now
    }

    var canCreate: Bool { onCreationStateChange != nil && !retired }
    var canDeleteConversation: Bool { false }
    /// Archived Chats deletes an archived chat's stored row even though the lists have no Delete: a chat
    /// someone archived isn't the one they may be talking in, and Hermes refuses to remove a live one.
    var canDeleteArchivedChats: Bool { true }
    var allowsLocalAgentReassignment: Bool { false }

    func coordinate(for visibleID: String) throws -> WorkspaceSessionCoordinate {
        try requireOwner()
        // The phone may first look while this chat has no binding. Register that read as well as hits.
        _ = coordinateAvailability.revision
        guard let coordinate = coordinate(of: bindings[visibleID]) else { throw WorkspaceClientError.invalidRequest }
        return coordinate
    }

    private func coordinate(of binding: Binding?) -> WorkspaceSessionCoordinate? {
        guard let binding else { return nil }
        return hasOwnership(binding) ? binding.coordinate : removingLiveBinding(binding).coordinate
    }

    /// The folder Hermes says this chat's session runs in; nil until Hermes has said.
    func folder(for visibleID: String) -> String? {
        guard let cwd = bindings[visibleID]?.cwd, !cwd.isEmpty else { return nil }
        return cwd
    }

    func activeSessionMappings() throws -> [DirectHermesActiveSessionMapping] {
        try requireOwner()
        var result: [DirectHermesActiveSessionMapping] = []
        var runtimeIDs = Set<String>()
        for (visibleID, binding) in bindings {
            guard hasOwnership(binding),
                  let runtimeID = binding.coordinate.runtimeSessionID,
                  let sessionKey = binding.runtimeSessionKey else { continue }
            guard runtimeIDs.insert(DirectHermesSessionIdentity.key(runtimeID)).inserted else {
                throw WorkspaceClientError.invalidResponse
            }
            result.append(.init(
                owner: owner,
                visibleID: visibleID,
                profileID: binding.coordinate.profileID,
                runtimeID: runtimeID,
                sessionKey: sessionKey
            ))
        }
        return result
    }

    /// `visibleID` is the chat the caller holds this runtime under. Every piece of a streamed
    /// answer reports its chat live, so when that chat's own entry already says so there is
    /// nothing to change: looking through every saved chat for each piece, and marking the list
    /// changed, cost more the more chats a computer held.
    func reconcileRuntimeLiveness(runtimeID: String, isActive: Bool, visibleID: String? = nil) throws {
        try requireOwner()
        try DirectHermesSessionValidation.coordinate(runtimeID)
        if let visibleID, let binding = bindings[visibleID], binding.record.isActive == isActive,
           binding.coordinate.runtimeSessionID.map({ DirectHermesSessionValidation.same($0, runtimeID) }) == true {
            return
        }
        let matches = bindings.keys.filter { id in
            bindings[id]?.coordinate.runtimeSessionID.map {
                DirectHermesSessionValidation.same($0, runtimeID)
            } == true
        }
        guard matches.count <= 1 else { throw WorkspaceClientError.invalidResponse }
        guard let id = matches.first, var binding = bindings[id] else { return }
        binding.record.isActive = isActive
        setBinding(binding, for: id)
    }

    func pendingCreation(profileID: String) throws -> DirectHermesSessionCreationState? {
        try requireOwner()
        try DirectHermesSessionValidation.coordinate(profileID, maximum: 128)
        return creations[DirectHermesSessionIdentity.key(profileID)]
    }

    func restoreCreationState(_ state: DirectHermesSessionCreationState) throws {
        try requireOwner()
        let state = try state.validated(for: owner)
        let key = DirectHermesSessionIdentity.key(state.profileID)
        guard !creatingProfiles.contains(key), creations[key] == nil,
              creations.count < 128 else { throw WorkspaceClientError.conflict }
        creations[key] = state
        if !usesOpenClaw, let stored = state.canonicalRegistryID {
            canonicalIDs[key] = Registry(id: stored, resolvedID: nil)
        }
    }

    func resetForAccountBoundary() {
        retired = true
        profiles = [:]
        ownershipRevision = UUID()
        setBindings([:])
        canonicalIDs = [:]
        creations = [:]
        creatingProfiles = []
        hydrationTokens = [:]
        historyWindows = [:]
        historyCacheOrder = []
        historyCacheBytes = [:]
        historyProjections = [:]
        listToken = nil
        replayEpoch = nil
        archivedKeys = []
    }

    func list() async throws -> [SessionRecord] {
        try await list(options: catalogListOptions)
    }

    /// The chats the app keeps a list of. A computer that runs scheduled tasks has a chat for
    /// each run, thousands of them, and no list shows one unless the person asks (Sessions ›
    /// Show Scheduled Runs). Hermes Desktop leaves them out of its recent chats the same way.
    /// Reading, matching and saving every one made each list read ten times the work (#996).
    /// A run that is working now still shows: live sessions are found on their own. Kanban workers'
    /// chats stay out the same way, until the Bots or Chats view asks for them.
    private var catalogListOptions: DirectHermesSessionListOptions {
        var options = DirectHermesSessionListOptions()
        if !listsScheduledRuns() { options.excludedSources.append("cron") }
        if listsKanbanWorkers() { options.excludedSources.removeAll { $0 == SessionRecord.kanbanSource } }
        return options
    }

    /// How many chats to take from each profile, newest first, when the computer lists more than
    /// the app holds. A profile keeps all of its chats while they fit; the ones that don't share
    /// what is left equally. `nil` is a profile whose page didn't say how many it has.
    nonisolated static func listQuotas(totals: [Int?], capacity: Int) -> [Int] {
        var quotas = Array(repeating: 0, count: totals.count)
        var remaining = max(0, capacity)
        let smallestFirst = totals.indices.sorted { (totals[$0] ?? .max) < (totals[$1] ?? .max) }
        for (position, index) in smallestFirst.enumerated() {
            quotas[index] = min(totals[index] ?? .max, remaining / (smallestFirst.count - position))
            remaining -= quotas[index]
        }
        return quotas
    }

    /// The chats one list read keeps. Under `maximumSessions`, so the live sessions, unsent chats and
    /// Bot Chats added after the read still fit.
    nonisolated static let listCapacity = DirectHermesSessionValidation.maximumSessions - 512

    func list(options: DirectHermesSessionListOptions) async throws -> [SessionRecord] {
        try validate(options)
        let token = UUID()
        listToken = token
        let ownershipTicket = ownershipRevision
        let startingRevisions = bindings.compactMapValues { $0.ownership?.revision }
        let loaded = try await loadProfiles()
        let discoversActiveSessions = options == DirectHermesSessionListOptions() || options == catalogListOptions
        let prefetch = DirectHermesCatalogPrefetch(
            fetch: { [weak self] operation, payload in
                guard let self else { throw CancellationError() }
                return try await self.perform(operation, payload)
            },
            isCurrent: { [weak self] in self?.listToken == token }
        )
        defer { prefetch.finish() }
        for profile in loaded { prefetchPages(of: profile, options: options, into: prefetch) }
        var records: [SessionRecord] = []
        var pending: [String: Binding] = [:]
        var claimedRetainedVisibleIDs = Set<String>()
        // A profile can have many sessions sharing one cwd. Resolve each
        // distinct path once for this authoritative catalog load; the result
        // is never inferred from the currently selected project.
        var projectAssociationsByCWD: [String: ProjectAssociation] = [:]
        var projectlessCWDs: Set<String> = []
        var unreadableRows = 0
        defer { Self.logUnreadableRows(unreadableRows) }
        // Every profile's first page says how many chats it has. More than the app holds is no
        // error: the list is then the newest of each profile, never no list at all (#1001).
        var firstPages: [[String: BighelpJSONValue]] = []
        for profile in loaded {
            firstPages.append(try await prefetch.value(.page(profile: profile.id, offset: 0), .sessionsList,
                                                       listPagePayload(profile, offset: 0, options: options)))
            try requireOwner()
            guard listToken == token else { throw CancellationError() }
        }
        let quotas = Self.listQuotas(totals: firstPages.map { $0["total"]?.integer }, capacity: Self.listCapacity)
        var leftOut = 0
        defer { Self.logLeftOutRows(leftOut) }
        for (position, profile) in loaded.enumerated() {
            var offset = 0
            var seen: Set<String> = []
            var taken = 0
            while taken < quotas[position] {
                let response = offset == 0 ? firstPages[position]
                    : try await prefetch.value(.page(profile: profile.id, offset: offset), .sessionsList,
                                               listPagePayload(profile, offset: offset, options: options))
                // A page that came early doesn't wait on the network: give typing and menus their
                // turn between pages, as one request after another did (#492).
                await Task.yield()
                try requireOwner()
                guard listToken == token else { throw CancellationError() }
                guard let rows = response["sessions"]?.array,
                      rows.count <= DirectHermesSessionValidation.maximumSessions,
                      response["offset"]?.integer == offset, response["limit"]?.integer == 100 else {
                    throw WorkspaceClientError.invalidResponse
                }
                if let total = response["total"]?.integer {
                    guard total >= 0 else { throw WorkspaceClientError.invalidResponse }
                }
                for row in rows where taken < quotas[position] {
                    guard let object = row.object else { throw WorkspaceClientError.invalidResponse }
                    // Hermes' idle sweep (`sessions.auto_archive`) archives a chat nobody touched for a few
                    // days. That's not the person's choice, so the chat stays; one someone archived doesn't.
                    if options.archived == .include, !options.keepsDeliberatelyArchived,
                       Self.isDeliberatelyArchived(object) { continue }
                    let stored = try DirectHermesSessionValidation.string(object["id"])
                    if !seen.insert(DirectHermesSessionIdentity.key(stored)).inserted {
                        // REST pages include pinned sessions as a back-fill on
                        // every page (Hermes 0.21.x sends them with `pinned: true`
                        // and no `has_more`). They are safe to skip after the first
                        // occurrence; any other repeat still means history changed.
                        guard response["has_more"]?.boolean != nil
                                || (try? DirectHermesSessionValidation.flag(object["pinned"])) == true else {
                            throw DirectHermesSessionError.historyChanged
                        }
                        continue
                    }
                    // A row the app can't read hides only itself, not every chat after it.
                    guard var binding = try? catalogBinding(object, profile: profile) else {
                        unreadableRows += 1
                        continue
                    }
                    if options.archived != .only { archivedKeys.subtract(identityKeys(binding)) }
                    binding = try coalescingSavedBinding(
                        binding,
                        claimedRetainedVisibleIDs: &claimedRetainedVisibleIDs
                    )
                    if let cwd = binding.cwd, !cwd.isEmpty {
                        let associationKey = projectAssociationKey(profile: profile, cwd: cwd)
                        if let association = projectAssociationsByCWD[associationKey] {
                            binding.record.workspaceID = association.id
                            binding.record.workspaceName = association.name
                        } else if projectlessCWDs.contains(associationKey) {
                            // A validated `project: null` response is an
                            // authoritative unassigned session.
                        } else if let association = try await projectAssociation(
                            for: cwd, profile: profile, prefetch: prefetch
                        ) {
                            projectAssociationsByCWD[associationKey] = association
                            binding.record.workspaceID = association.id
                            binding.record.workspaceName = association.name
                        } else {
                            projectlessCWDs.insert(associationKey)
                        }
                    }
                    guard pending[binding.record.id] == nil else { throw WorkspaceClientError.invalidResponse }
                    pending[binding.record.id] = binding
                    records.append(binding.record)
                    taken += 1
                    guard records.count <= DirectHermesSessionValidation.maximumSessions else {
                        throw WorkspaceClientError.capacityExceeded
                    }
                }
                let hasMore = Self.pageHasMore(response, offset: offset, rows: rows.count)
                if rows.isEmpty || !hasMore { break }
                offset += response["limit"]?.integer ?? rows.count
                // Pages of rows the list doesn't keep (archived, repeated) must still end.
                guard offset <= DirectHermesSessionValidation.maximumSessions else { break }
            }
            if taken >= quotas[position], let total = firstPages[position]["total"]?.integer {
                leftOut += max(0, total - taken)
            }
        }
        if !discoversActiveSessions {
            try requireOwner()
            guard listToken == token else { throw CancellationError() }
            var committed = pending.mapValues(preservingLiveBinding)
            for (id, current) in bindings where committed[id] == nil
                && (current.coordinate.runtimeSessionID != nil || current.durability == .draft) {
                committed[id] = hasOwnership(current) ? current : removingLiveBinding(current)
            }
            guard committed.count <= DirectHermesSessionValidation.maximumSessions else {
                throw WorkspaceClientError.capacityExceeded
            }
            setBindings(committed)
            return records
        }
        // active_list is process-global. REST membership never attributes its
        // runtime handles; enrich only after independent, epoch-fenced proof.
        var discovered: [OwnedActiveSession]?
        do {
            discovered = try await discoverActiveSessions(profiles: loaded, token: token,
                                                          ownershipTicket: ownershipTicket)
        } catch is CancellationError {
            throw CancellationError()
        } catch WorkspaceClientError.ownerChanged {
            throw WorkspaceClientError.ownerChanged
        } catch {
            discovered = nil
        }
        try requireOwner()
        guard listToken == token else { throw CancellationError() }
        if ownershipRevision != ownershipTicket { discovered = nil }
        var committed: [String: Binding] = [:]
        let savedRecords = records
        records = []
        for profile in loaded {
            // The records already follow REST order. Reuse it instead of sorting
            // thousands of dictionary entries again on the main actor.
            var rows = savedRecords.compactMap { record -> Binding? in
                guard let row = pending[record.id],
                      DirectHermesSessionValidation.same(row.coordinate.profileID, profile.id) else { return nil }
                return row
            }
            if let discovered {
                rows = rows.map(removingLiveBinding)
                let savedRows = rows
                do {
                    try overlayActiveSessions(discovered.filter {
                        DirectHermesSessionValidation.same($0.ownership.profileID, profile.id)
                    }, profile: profile, bindings: &rows)
                } catch {
                    rows = savedRows
                }
            } else {
                rows = rows.map(preservingLiveBinding)
            }
            var represented = Set(rows.map { $0.record.id })
            for current in bindings.values where
                DirectHermesSessionValidation.same(current.coordinate.profileID, profile.id)
                && !represented.contains(current.record.id) {
                // Keep local draft intent even when its runtime is now gone.
                // A failed optional discovery may retain only proven live facts.
                let ownDraft = current.durability == .draft && !current.isLiveDiscoveryOnly
                let newerReceipt = current.ownership.map {
                    $0.isReceipt && $0.revision != startingRevisions[current.record.id]
                } == true && hasOwnership(current)
                guard ownDraft || newerReceipt || (discovered == nil && hasOwnership(current)) else { continue }
                rows.append((newerReceipt || discovered == nil) && hasOwnership(current) ? current : removingLiveBinding(current))
                represented.insert(current.record.id)
            }
            if let canonical = profile.canonical,
               let appID = try? DirectHermesSessionIdentity.appID(owner: owner, profileID: profile.id,
                                                                 anchorID: canonical.id),
               let index = rows.firstIndex(where: { $0.record.id == appID }) {
                if rows[index].catalog == nil,
                   let refreshed = try? canonicalRecord(profile: profile, canonical: canonical, existing: rows[index].record) {
                    rows[index].record = refreshed
                }
            } else if !(usesOpenClaw && rows.contains { $0.record.isMainChat }),
                      let canonical = canonicalBotChat(profile, represented: represented) {
                rows.append(canonical)
                represented.insert(canonical.record.id)
            }
            for var row in rows {
                if let current = bindings[row.record.id], let proof = current.ownership,
                   proof.isReceipt, proof.revision != startingRevisions[row.record.id], hasOwnership(current) {
                    // A create/resume completed while catalog reads suspended.
                    row = current
                }
                if row.coordinate.runtimeSessionID != nil && !hasOwnership(row) { row = removingLiveBinding(row) }
                committed[row.record.id] = row
                records.append(row.record)
            }
        }
        // Retain remote row identity for an already mounted conversation, but
        // do not advertise an absent/unproven remote draft in the sidebar.
        for (id, current) in bindings where committed[id] == nil && current.isLiveDiscoveryOnly {
            committed[id] = removingLiveBinding(current)
        }
        guard committed.count <= DirectHermesSessionValidation.maximumSessions else {
            throw WorkspaceClientError.capacityExceeded
        }
        setBindings(committed)
        return records
    }

    func search(_ query: String, profileID: String, limit: Int = 20) async throws -> [DirectHermesSessionSearchResult] {
        _ = try DirectHermesSessionValidation.text(query, maximum: 4096, allowsEmpty: false)
        guard (1...100).contains(limit) else { throw WorkspaceClientError.invalidRequest }
        let profile = try await requireProfile(profileID)
        let response = try await perform(.sessionSearch, [
            "profile": .string(profile.id), "q": .string(query), "limit": .integer(limit),
            "exclude_sources": .string("tool,kanban,bot_room"),
        ])
        guard let rows = response["results"]?.array, rows.count <= limit else { throw WorkspaceClientError.invalidResponse }
        var result: [DirectHermesSessionSearchResult] = []
        var seen: Set<String> = []
        var pending: [String: Binding] = [:]
        var projectAssociationsByCWD: [String: ProjectAssociation] = [:]
        var projectlessCWDs: Set<String> = []
        for row in rows {
            guard var object = row.object else { throw WorkspaceClientError.invalidResponse }
            let stored = try DirectHermesSessionValidation.string(object["id"] ?? object["session_id"])
            if let returned = object["profile"]?.string,
               !DirectHermesSessionValidation.same(returned, profile.id) { throw WorkspaceClientError.invalidResponse }
            object["id"] = .string(stored)
            object["profile"] = .string(profile.id)
            var binding = try catalogBinding(object, profile: profile)
            if let cwd = binding.cwd, !cwd.isEmpty {
                let associationKey = projectAssociationKey(profile: profile, cwd: cwd)
                if let association = projectAssociationsByCWD[associationKey] {
                    binding.record.workspaceID = association.id
                    binding.record.workspaceName = association.name
                } else if projectlessCWDs.contains(associationKey) {
                    // Keep a validated project:null association unassigned.
                } else if let association = try await projectAssociation(for: cwd, profile: profile) {
                    projectAssociationsByCWD[associationKey] = association
                    binding.record.workspaceID = association.id
                    binding.record.workspaceName = association.name
                } else {
                    projectlessCWDs.insert(associationKey)
                }
            }
            guard seen.insert(binding.record.id).inserted else { throw WorkspaceClientError.invalidResponse }
            let snippet = try DirectHermesSessionValidation.optionalText(object["snippet"], maximum: 64 * 1024) ?? ""
            result.append(.init(record: binding.record, snippet: snippet))
            pending[binding.record.id] = preservingLiveBinding(binding)
        }
        guard Set(bindings.keys).union(pending.keys).count <= DirectHermesSessionValidation.maximumSessions else {
            throw WorkspaceClientError.capacityExceeded
        }
        for (id, binding) in pending { setBinding(preservingLiveBinding(binding), for: id) }
        return result
    }

    func resolveCanonicalChat(profileID: String, previouslyKnownID: String? = nil) async throws -> DirectHermesCanonicalChatResolution {
        // OpenClaw's Main lookup refreshes the roster and describes this agent’s key.
        // A warm tap need not enumerate every other agent’s conversations first.
        let profile: Profile
        if usesOpenClaw { profile = try await knownProfile(profileID) }
        else { profile = try await requireProfile(profileID) }
        let key = DirectHermesSessionIdentity.key(profileID)
        if !usesOpenClaw, let previouslyKnownID {
            try DirectHermesSessionValidation.coordinate(previouslyKnownID)
            if canonicalIDs[key] == nil { canonicalIDs[key] = .init(id: previouslyKnownID, resolvedID: nil) }
        }
        if !usesOpenClaw, let canonical = profile.canonical {
            canonicalIDs[key] = canonical
            return .resolved(try await openRegistry(canonical, profile: profile))
        }
        if let canonical = try await registry(profileID: profile.id) {
            canonicalIDs[key] = canonical
            return .resolved(try await openRegistry(canonical, profile: profile))
        }
        // Old OpenClaw creation receipts can name a separate Bighelp Bot Chat. The
        // gateway's current Main key is the only authority, including on reconnect.
        if usesOpenClaw { return .notCreated(profileID: profile.id) }
        // Hermes' exact-title lookup skips a Bot Chat someone retired (archived) and
        // restores one archived by accident, so none means the agent has none: the
        // caller makes one. (Resuming "Bot Chat" by title here reopened retired ones.)
        if let known = canonicalIDs[key] {
            // One that's merely missing from the lookup is never replaced.
            guard (try? await isRetiredBotChat(known.id, profileID: profile.id)) == true else {
                throw DirectHermesSessionError.canonicalMissing(profileID: profile.id, knownID: known.id)
            }
            forgetBotChat(profileKey: key)
        }
        return .notCreated(profileID: profile.id)
    }

    /// A Bot Chat this connection knew that has since been archived or renamed,
    /// here or anywhere else: retired, so the agent gets a new one.
    private func isRetiredBotChat(_ id: String, profileID: String) async throws -> Bool {
        let row = try await detail(profileID: profileID, storedID: id)
        return row["archived"]?.boolean == true || row["title"]?.string != "Bot Chat"
    }

    private func forgetBotChat(profileKey key: String) {
        canonicalIDs[key] = nil
        canonicalTitleTaken.remove(key)
    }

    /// Hermes refuses to rename a hidden chat titled "Bot Chat": hidden is what makes it
    /// the agent's Bot Chat. Shown in the list, it's a regular chat to rename, and the
    /// agent's next Bot Chat is a new one.
    private func releaseBotChat(_ registryID: String, profileID: String) async throws {
        guard !usesOpenClaw else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        let receipt = try await sessionEdits.setHidden(registryID, profile: profileID, hidden: false)
        guard receipt.response["ok"]?.boolean == true else { throw WorkspaceClientError.invalidResponse }
        forgetBotChat(profileKey: DirectHermesSessionIdentity.key(profileID))
    }

    /// Hides, archives, titles and deletes saved chats the way the host takes them
    /// (`DirectHermesSessionEditor`: the socket's own methods first).
    private var sessionEdits: DirectHermesSessionEditor {
        DirectHermesSessionEditor(perform: { [self] operation, payload in try await perform(operation, payload) })
    }

    /// Read coverage only from this owner's matching retained history window.
    /// Ambiguous stored variants keep their source rows but still cover a live ID.
    func canonicalToolCallIDs(for record: SessionRecord) -> Set<String> {
        do { try requireOwner() } catch { return [] }
        guard let window = historyWindows[record.id],
              let projection = historyProjections[record.id],
              record.agentIDs == bindings[record.id]?.record.agentIDs,
              record.remoteStoredID.map({ DirectHermesSessionValidation.same($0, window.storedID) }) == true else { return [] }
        return Set(projection.tools.compactMap(\.toolCallID))
    }

    /// Reuse an already validated runtime; recovery supplies fresh live state.
    func attachedSession(_ record: SessionRecord) throws -> DirectHermesResolvedSession? {
        let candidate = try candidate(for: record)
        guard hasOwnership(candidate) else { return nil }
        return descriptor(candidate)
    }

    /// Called only by explicit retained-session reattachment, never discovery.
    /// Revoke the exact stale handle without discarding its durable coordinate.
    func invalidateRuntimeBinding(_ record: SessionRecord, runtimeID: String) throws {
        _ = try candidate(for: record)
        guard let current = bindings[record.id], let runtime = current.coordinate.runtimeSessionID else { return }
        guard DirectHermesSessionValidation.same(runtime, runtimeID) else {
            throw WorkspaceClientError.ownerChanged
        }
        setBinding(removingLiveBinding(current), for: record.id)
    }

    func resolveSession(_ record: SessionRecord) async throws -> DirectHermesResolvedSession {
        let candidate = try candidate(for: record)
        let profile = try await knownProfile(candidate.coordinate.profileID)
        let receipt: (response: [String: BighelpJSONValue], epoch: String?)
        let live = hasOwnership(candidate) ? candidate.coordinate.runtimeSessionID : nil
        if let live {
            receipt = try await performReceipt(.sessionActivate, [
                "profile": .string(profile.id), "session_id": .string(live), "omit_messages": .boolean(true),
            ], expectedOwnership: candidate.ownership)
        } else {
            receipt = try await resume(profileID: profile.id, storedID: candidate.anchorID)
        }
        let binding: Binding
        do {
            binding = try attachedBinding(receipt.response, original: candidate, profile: profile,
                                          expectedRuntime: live, receiptEpoch: receipt.epoch)
        } catch {
            if live != nil, let current = bindings[record.id],
               current.ownership?.revision == candidate.ownership?.revision {
                setBinding(removingLiveBinding(current), for: record.id)
            }
            throw error
        }
        setBinding(binding, for: record.id)
        return descriptor(binding)
    }

    func create(kind: SessionKind, agentIDs: [String]) async throws -> SessionRecord {
        guard kind == .direct, agentIDs.count == 1, let profileID = agentIDs.first else {
            throw WorkspaceClientError.invalidRequest
        }
        return try await createOrdinarySession(profileID: profileID).record
    }

    func createOrdinarySession(profileID: String) async throws -> DirectHermesResolvedSession {
        try await createOrdinarySession(profileID: profileID, folder: nil, title: nil, runtime: .init())
    }

    /// A coding session: a new chat in exactly `folder` (a project's worktree or checkout),
    /// named `title`. Unlike a chat in the selected project, it never falls back to
    /// another folder: work meant for a worktree must not land somewhere else.
    func createSession(agentID: String, folder: String, title: String,
                       runtime: SessionStartRuntime) async throws -> SessionRecord {
        try await createCodingSession(agentID: agentID, folder: folder, title: title,
                                      runtime: runtime, creationID: nil)
    }

    func createSession(agentID: String, folder: String, title: String,
                       runtime: SessionStartRuntime, creationID: UUID) async throws -> SessionRecord {
        try await createCodingSession(agentID: agentID, folder: folder, title: title,
                                      runtime: runtime, creationID: creationID)
    }

    private func createCodingSession(agentID: String, folder: String, title: String,
                                     runtime: SessionStartRuntime, creationID: UUID?) async throws -> SessionRecord {
        try DirectHermesSessionValidation.hostPath(folder)
        let title = try DirectHermesSessionValidation.text(title, maximum: 240, allowsEmpty: false)
        return try await createOrdinarySession(
            profileID: agentID, folder: folder, title: title, runtime: runtime, creationID: creationID
        ).record
    }

    private func createOrdinarySession(profileID: String, folder: String?, title: String?,
                                       runtime: SessionStartRuntime,
                                       creationID: UUID? = nil) async throws -> DirectHermesResolvedSession {
        try requireOwner()
        try DirectHermesSessionValidation.coordinate(profileID, maximum: 128)
        // The agent picker/catalog already loaded this owner-scoped profile.
        // Canonical registry resolution keeps its fresh discovery path; an
        // ordinary new chat needs only the chosen profile and Hermes create.
        let profile = try await knownProfile(profileID)
        let key = DirectHermesSessionIdentity.key(profileID)
        try beginCreation(key: key, profileID: profileID)
        defer { creatingProfiles.remove(key) }
        // Only the agent's first canonical chat must be reconciled before another
        // create: a duplicate there would compete for its registry. An unfinished
        // ordinary new chat can at most leave one unused empty chat on the host,
        // so a new attempt replaces it. (Blocking here used to lock an agent out
        // of new chats for good, across restarts, after one timed-out create.)
        // A Bot Chat whose title was asked for is settled by the registry: it has the chat,
        // or the title never landed. Either way a new chat is safe. One whose title was never
        // asked for can't hold the agent's Bot Chat, so it doesn't hold up a new chat either
        // (#440: refusing here locked an agent out of every new chat after one lost reply).
        if !usesOpenClaw, var pending = creations[key], pending.purpose == .firstCanonical,
           pending.phase == .titleRequested || pending.phase == .awaitingRegistry {
            if let found = try await registry(profileID: profileID) {
                canonicalIDs[key] = found
                pending.phase = .canonicalResolved
                pending.canonicalRegistryID = found.id
            } else {
                pending.phase = .complete
            }
            try retain(pending)
        }
        var state = try await newCreation(profile: profile, purpose: .ordinary, folder: folder,
                                          intentID: creationID)
        let binding: Binding
        do {
            binding = try await dispatchCreate(&state, profile: profile, title: title, startOn: runtime)
        } catch DirectHermesSessionError.workspaceNotConfirmed where state.requestedCWD != nil && folder == nil {
            // Hermes starts a chat only in a folder that exists, else somewhere
            // else. A project whose folder is gone must not lock its agent out of
            // new chats: start it without the project, in the agent's own folder.
            state = try await newCreation(profile: profile, purpose: .ordinary, inProjectFolder: false,
                                          intentID: creationID)
            binding = try await dispatchCreate(&state, profile: profile)
        }
        state.phase = .complete
        try retain(state)
        setBinding(binding, for: binding.record.id)
        return descriptor(binding)
    }

    /// Call only for an explicitly authorized first chat, such as after a
    /// confirmed new-profile creation. Registry absence alone is not consent.
    func createFirstCanonicalChat(profileID: String) async throws -> DirectHermesResolvedSession {
        let profile = try await requireProfile(profileID)
        let key = DirectHermesSessionIdentity.key(profileID)
        guard !canonicalTitleTaken.contains(key) else { throw WorkspaceClientError.rejected(code: "4022") }
        try beginCreation(key: key, profileID: profileID)
        defer { creatingProfiles.remove(key) }
        if let found = try await registry(profileID: profileID) {
            canonicalIDs[key] = found
            let resolved = try await openRegistry(found, profile: profile)
            if var pending = creations[key], pending.purpose == .firstCanonical {
                pending.phase = .canonicalResolved
                pending.canonicalRegistryID = found.id
                try retain(pending)
            }
            return resolved
        }
        if usesOpenClaw {
            return try await ensureOpenClawMain(profile)
        }
        if let known = canonicalIDs[key] {
            throw DirectHermesSessionError.canonicalMissing(profileID: profileID, knownID: known.id)
        }
        var state: DirectHermesSessionCreationState
        var binding: Binding
        if let pending = creations[key], pending.purpose == .firstCanonical, pending.phase != .complete,
           pending.phase != .canonicalResolved, pending.storedSessionID == nil {
            // #440: the create's reply was lost before any title was asked for, so this attempt can't
            // hold the agent's Bot Chat. Create again under the same key: Hermes hands back the same
            // session while it still has it, else makes a fresh one. Never a permanent refusal.
            if let made = try await hermesMadeBotChat(pending, profile: profile) { return made }
            state = pending
            binding = try await dispatchCreate(&state, profile: profile)
        } else if let pending = creations[key], pending.purpose == .firstCanonical, pending.phase != .complete,
                  pending.phase != .canonicalResolved, let stored = pending.storedSessionID {
            // Hermes made its session: resume it and finish (title, registry) from there.
            state = pending
            let record = try draftRecord(profile: profile, storedID: stored, title: "Bot Chat")
            let candidate = try Binding(
                coordinate: WorkspaceSessionCoordinate(owner: owner, profileID: profileID, sessionID: record.id,
                                                       storedSessionID: stored, runtimeSessionID: nil),
                anchorID: stored, record: record, durability: .draft, cwd: pending.requestedCWD,
                canonicalRegistryID: nil
            )
            let receipt = try await resume(profileID: profileID, storedID: stored)
            binding = try attachedBinding(receipt.response, original: candidate, profile: profile, receiptEpoch: receipt.epoch)
            if let requested = state.requestedCWD,
               binding.cwd.map({ DirectHermesSessionValidation.sameFolder($0, requested) }) != true {
                throw DirectHermesSessionError.workspaceNotConfirmed
            }
        } else {
            state = try await newCreation(profile: profile, purpose: .firstCanonical)
            if let made = try await hermesMadeBotChat(state, profile: profile) { return made }
            binding = try await dispatchCreate(&state, profile: profile)
        }
        guard let runtime = binding.coordinate.runtimeSessionID else { throw WorkspaceClientError.invalidResponse }
        state.runtimeSessionID = runtime
        state.phase = .titleRequested
        try persistBeforeDispatch(state)
        do {
            let title = try await perform(.sessionTitle, ["session_id": .string(runtime), "title": .string("Bot Chat")])
            guard title["pending"]?.boolean == false, title["title"]?.string == "Bot Chat" else {
                throw DirectHermesSessionError.creationUnconfirmed(profileID: profileID)
            }
        } catch let error as WorkspaceClientError {
            if case .rejected(code: "4022", _) = error {
                if let winner = try await registry(profileID: profileID) {
                    canonicalIDs[key] = winner
                    let resolved = try await openRegistry(winner, profile: profile)
                    state.phase = .canonicalResolved
                    state.canonicalRegistryID = winner.id
                    try retain(state)
                    return resolved
                }
                if let holder = try await resumeCanonicalByTitle(profile: profile) {
                    state.phase = .canonicalResolved
                    state.canonicalRegistryID = canonicalIDs[key]?.id
                    try retain(state)
                    if let stored = binding.coordinate.storedSessionID {
                        _ = try? await sessionEdits.delete(stored, profile: profileID)
                    }
                    return holder
                }
                // A chat Hermes doesn't list (one from its API server) holds the
                // title, so this agent has no Bot Chat here. Settle the attempt: it
                // must not block new chats or make another empty chat every tap.
                canonicalTitleTaken.insert(key)
                state.phase = .complete
                try retain(state)
                // The empty chat made for it goes too, so none piles up on the host.
                if let stored = binding.coordinate.storedSessionID {
                    _ = try? await sessionEdits.delete(stored, profile: profileID)
                }
            }
            throw error
        }
        state.phase = .awaitingRegistry
        try retain(state)
        guard let registered = try await registry(profileID: profileID) else {
            throw DirectHermesSessionError.creationUnconfirmed(profileID: profileID)
        }
        canonicalIDs[key] = registered
        let resolved = try await openRegistry(registered, profile: profile)
        state.phase = .canonicalResolved
        state.canonicalRegistryID = registered.id
        try retain(state)
        return resolved
    }

    /// The adapter ensures the agent's native Main key. Never retry as an ordinary
    /// chat, ask Hermes to claim a title, or apply a selected project to this key.
    private func ensureOpenClawMain(_ profile: Profile) async throws -> DirectHermesResolvedSession {
        var state = try await newCreation(profile: profile, purpose: .firstCanonical, inProjectFolder: false)
        try persistBeforeDispatch(state)
        let receipt = try await performReceipt(.sessionCreate, [
            "profile": .string(profile.id), "openclaw_main": .boolean(true),
            "idempotency_key": .string(state.intentID.lowercased()),
        ])
        let stored = try DirectHermesSessionValidation.string(receipt.response["stored_session_id"])
        let main = Registry(id: stored, resolvedID: nil)
        let resolved = try await openRegistry(main, profile: profile, receipt: receipt)
        canonicalIDs[DirectHermesSessionIdentity.key(profile.id)] = main
        state.phase = .canonicalResolved
        state.canonicalRegistryID = stored
        try retain(state)
        return resolved
    }

    func hydrate(_ record: SessionRecord) async throws -> SessionRecord {
        try await hydrate(record, onProgress: { _ in })
    }

    func hydrate(_ record: SessionRecord, onProgress: @escaping SessionHydrationProgress) async throws -> SessionRecord {
        var binding = try candidate(for: record)
        let startingStoredID = binding.coordinate.storedSessionID
        let token = UUID()
        hydrationTokens[record.id] = token
        var rows: [DirectHermesHistoryRow] = []
        var seen: Set<Int> = []
        var bytes = 0
        var first = true
        while true {
            let offset = first ? 0 : rows.count - 1
            let limit = first ? 200 : 201
            let page = try await historyPage(binding: binding, offset: offset, limit: limit, order: "oldest")
            try requireHydration(record.id, token: token, startingStoredID: startingStoredID, receivedStoredID: page.storedID)
            if first {
                binding = try rebinding(binding, storedID: page.storedID)
            } else {
                guard DirectHermesSessionValidation.same(page.storedID, binding.coordinate.storedSessionID ?? ""),
                      let anchor = rows.last, let repeated = page.rows.first,
                      try sameRow(anchor, repeated) else { throw DirectHermesSessionError.historyChanged }
            }
            let newRows = first ? page.rows : Array(page.rows.dropFirst())
            for row in newRows {
                guard seen.insert(row.id).inserted else { throw DirectHermesSessionError.historyChanged }
                bytes += try JSONEncoder().encode(BighelpJSONValue.object(row.raw)).count
                guard rows.count < DirectHermesSessionValidation.maximumHistoryRows,
                      bytes <= DirectHermesSessionValidation.maximumHistoryBytes else {
                    throw WorkspaceClientError.capacityExceeded
                }
                rows.append(row)
            }
            if page.returned < page.limit { break }
            guard !newRows.isEmpty else { throw DirectHermesSessionError.historyChanged }
            first = false
        }
        let projected = try project(rows: rows, source: record, binding: binding)
        let hydrated = projected.record
        try requireHydration(record.id, token: token, startingStoredID: startingStoredID,
                             receivedStoredID: binding.coordinate.storedSessionID ?? binding.anchorID)
        try onProgress(hydrated)
        try requireHydration(record.id, token: token, startingStoredID: startingStoredID,
                             receivedStoredID: binding.coordinate.storedSessionID ?? binding.anchorID)
        setBinding(preservingLiveBinding(bindingWithRecord(binding, record: hydrated)), for: record.id)
        retainHistory(id: record.id, projection: projected.projection,
                      window: .init(storedID: binding.coordinate.storedSessionID ?? binding.anchorID, rows: rows, nextOffset: nil),
                      bytes: bytes)
        return hydrated
    }

    func hydratePage(_ record: SessionRecord, offset: Int?, turnLimit: Int) async throws -> SessionHydrationPage {
        guard (1...10).contains(turnLimit), offset == nil || offset! > 0 else {
            throw WorkspaceClientError.invalidRequest
        }
        var binding = try candidate(for: record)
        let startingStoredID = binding.coordinate.storedSessionID
        let token = UUID()
        hydrationTokens[record.id] = token
        let rowLimit = min(400, turnLimit * 40)
        let page: HistoryPage
        let combined: [DirectHermesHistoryRow]
        let nextOffset: Int?
        if let offset {
            guard let window = historyWindows[record.id], window.nextOffset == offset,
                  let oldest = window.rows.first else { throw DirectHermesSessionError.historyChanged }
            binding = try rebinding(binding, storedID: window.storedID)
            page = try await historyPage(binding: binding, offset: offset - 1, limit: rowLimit + 1, order: "latest")
            try requireHydration(record.id, token: token, startingStoredID: startingStoredID, receivedStoredID: page.storedID)
            guard DirectHermesSessionValidation.same(page.storedID, window.storedID),
                  let anchor = page.rows.last, try sameRow(oldest, anchor) else {
                throw DirectHermesSessionError.historyChanged
            }
            let older = Array(page.rows.dropLast())
            guard Set(older.map(\.id)).isDisjoint(with: Set(window.rows.map(\.id))) else {
                throw DirectHermesSessionError.historyChanged
            }
            combined = older + window.rows
            nextOffset = page.returned == page.limit ? combined.count : nil
        } else {
            page = try await historyPage(binding: binding, offset: 0, limit: rowLimit, order: "latest")
            try requireHydration(record.id, token: token, startingStoredID: startingStoredID, receivedStoredID: page.storedID)
            binding = try rebinding(binding, storedID: page.storedID)
            if let window = historyWindows[record.id], let held = try rows(of: window, before: page) {
                combined = held + page.rows
                nextOffset = window.nextOffset == nil || page.returned < page.limit ? nil : combined.count
            } else {
                combined = page.rows
                nextOffset = page.returned == page.limit ? combined.count : nil
            }
        }
        let bytes = try combined.reduce(0) { sum, row in
            sum + (try JSONEncoder().encode(BighelpJSONValue.object(row.raw)).count)
        }
        guard combined.count <= DirectHermesSessionValidation.maximumHistoryRows,
              bytes <= DirectHermesSessionValidation.maximumHistoryBytes else {
            throw WorkspaceClientError.capacityExceeded
        }
        let projected = try project(rows: combined, source: record, binding: binding)
        let hydrated = projected.record
        try requireHydration(record.id, token: token, startingStoredID: startingStoredID, receivedStoredID: page.storedID)
        setBinding(preservingLiveBinding(bindingWithRecord(binding, record: hydrated)), for: record.id)
        retainHistory(id: record.id, projection: projected.projection,
                      window: .init(storedID: page.storedID, rows: combined, nextOffset: nextOffset), bytes: bytes)
        return SessionHydrationPage(record: hydrated, nextOffset: nextOffset)
    }

    /// Creates a native Hermes branch at the exact visible message selected by
    /// the caller.  The branch endpoint counts visible messages, while the
    /// catalog may only have retained its latest page, so hydrate the complete
    /// source transcript before deriving the checkpoint.
    func fork(record: SessionRecord, throughItemID: String) async throws -> SessionRecord {
        let resolved = try await resolveSession(record)
        let hydrated = try await hydrate(resolved.record)
        try requireOwner()

        guard hydrated.kind == .direct, hydrated.agentIDs.count == 1,
              let checkpointIndex = hydrated.items.firstIndex(where: { $0.id == throughItemID }),
              let checkpointText = Self.messageText(hydrated.items[checkpointIndex]),
              !checkpointText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorkspaceClientError.invalidRequest
        }
        let prefix = Array(hydrated.items.prefix(through: checkpointIndex))
        let branchMessages = prefix.compactMap { item -> (TimelineItem, String)? in
            guard let text = Self.messageText(item),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return (item, text)
        }
        let count = branchMessages.count
        guard count > 0, count <= DirectHermesSessionValidation.maximumHistoryRows,
              branchMessages.contains(where: { $0.0.role == .human }) else {
            throw WorkspaceClientError.invalidRequest
        }

        let binding = try candidate(for: hydrated)
        guard let runtime = binding.coordinate.runtimeSessionID else {
            throw WorkspaceClientError.invalidResponse
        }
        let parentStored = binding.coordinate.storedSessionID ?? binding.anchorID
        let title = try Self.forkTitle(hydrated.title)
        let receipt = try await performReceipt(.sessionBranch, [
            "session_id": .string(runtime), "count": .integer(count), "name": .string(title),
        ], expectedOwnership: binding.ownership)
        let response = receipt.response
        try requireOwner()

        let childRuntime = try DirectHermesSessionValidation.string(response["session_id"])
        let childStored = try DirectHermesSessionValidation.string(response["stored_session_id"])
        guard !DirectHermesSessionValidation.same(childRuntime, runtime),
              !DirectHermesSessionValidation.same(childStored, parentStored),
              let returnedTitle = try DirectHermesSessionValidation.optionalText(response["title"], maximum: 240),
              returnedTitle == title,
              let parent = response["parent"]?.string,
              DirectHermesSessionValidation.same(parent, parentStored),
              let returnedCount = response["message_count"]?.integer,
              returnedCount == count,
              let values = response["messages"]?.array,
              values.count == count,
              let info = response["info"]?.object,
              let returnedProfile = info["profile_name"]?.string,
              DirectHermesSessionValidation.same(returnedProfile, binding.coordinate.profileID) else {
            throw WorkspaceClientError.invalidResponse
        }
        try DirectHermesSessionValidation.coordinate(childStored)
        guard let running = try DirectHermesSessionValidation.flag(info["running"]) else {
            throw WorkspaceClientError.invalidResponse
        }
        let model = try DirectHermesSessionValidation.optionalText(info["model"], maximum: 512)
        let provider = try DirectHermesSessionValidation.optionalText(info["provider"], maximum: 128)
        var userTurn = 0
        for (index, value) in values.enumerated() {
            let expected = branchMessages[index]
            let expectedRole: String
            switch expected.0.role {
            case .human:
                expectedRole = "user"
                userTurn += 1
            case .assistant:
                expectedRole = "assistant"
            }
            guard let object = value.object,
                  object["role"]?.string == expectedRole,
                  let returnedText = try DirectHermesSessionValidation.optionalText(object["text"], maximum: 1_048_576),
                  returnedText == expected.1,
                  object["row_id"].map({ raw in
                      guard let rowID = raw.integer, let expectedID = Self.historyRowID(expected.0) else { return false }
                      return rowID == expectedID
                  }) ?? true else {
                throw WorkspaceClientError.invalidResponse
            }
            let checkpoint = SessionForkCheckpoint(
                userTurn: userTurn, role: expected.0.role == .human ? .user : .assistant,
                content: expected.1
            )
            guard checkpoint.matches(content: returnedText) else {
                throw WorkspaceClientError.invalidResponse
            }
        }

        let childID = try DirectHermesSessionIdentity.appID(
            owner: owner, profileID: binding.coordinate.profileID, anchorID: childStored
        )
        guard childID != hydrated.id, bindings[childID] == nil else {
            throw WorkspaceClientError.invalidResponse
        }
        var child = SessionRecord(
            id: childID, kind: .direct, agentIDs: [binding.coordinate.profileID],
            title: returnedTitle, remoteStoredID: childStored, remoteSource: hydrated.remoteSource,
            openClawMain: usesOpenClaw ? false : nil,
            workspaceID: hydrated.workspaceID, workspaceName: hydrated.workspaceName,
            parentSessionID: hydrated.id, items: branchMessages.map { $0.0 },
            activityVisibility: hydrated.activityVisibility, isActive: running,
            isPinned: false, createdAt: now(), updatedAt: now(),
            hasAcceptedMessage: branchMessages.contains { $0.0.role == .human }
        )
        if let model, !model.isEmpty {
            child.sessionRuntime = .init(model: model, provider: provider, observedAt: now())
        }
        let childBinding = try Binding(
            coordinate: .init(owner: owner, profileID: binding.coordinate.profileID, sessionID: childID,
                              storedSessionID: childStored, runtimeSessionID: childRuntime),
            anchorID: childStored, record: child, durability: .persisted, cwd: nil,
            canonicalRegistryID: nil, runtimeSessionKey: childStored,
            ownership: .init(runtimeID: childRuntime, sessionKey: childStored,
                             profileID: binding.coordinate.profileID, epoch: receipt.epoch, isReceipt: true)
        )
        setBinding(childBinding, for: childID)
        return child
    }

    private func historyPage(binding: Binding, offset: Int, limit: Int, order: String) async throws -> HistoryPage {
        let response = try await perform(.sessionHistory, [
            "session_id": .string(binding.coordinate.storedSessionID ?? binding.anchorID),
            "profile": .string(binding.coordinate.profileID), "limit": .integer(limit),
            "offset": .integer(offset), "order": .string(order), "include_compacted": .boolean(true),
        ])
        let stored = try DirectHermesSessionValidation.string(response["session_id"])
        // Hermes can follow compacted lineage. A different OpenClaw session ID
        // means a different transcript, even when it now uses the same key.
        if usesOpenClaw, !DirectHermesSessionValidation.same(stored, binding.anchorID) {
            throw WorkspaceClientError.invalidResponse
        }
        if let profile = response["profile"] {
            guard let profile = profile.string,
                  DirectHermesSessionValidation.same(profile, binding.coordinate.profileID) else {
                throw WorkspaceClientError.invalidResponse
            }
        }
        let values = response["messages"]?.array ?? response["data"]?.array
        guard let values, values.count <= limit,
              let pagination = response["pagination"]?.object,
              pagination["offset"]?.integer == offset, pagination["limit"]?.integer == limit,
              pagination["order"]?.string == order, pagination["returned"]?.integer == values.count else {
            throw WorkspaceClientError.invalidResponse
        }
        let rows = try values.map { try DirectHermesHistoryRow($0, sessionID: stored) }
        guard Set(rows.map(\.id)).count == rows.count else { throw DirectHermesSessionError.historyChanged }
        return .init(storedID: stored, rows: rows, returned: rows.count, limit: limit)
    }

    private func project(rows: [DirectHermesHistoryRow], source: SessionRecord, binding: Binding) throws
        -> (record: SessionRecord, projection: DirectHermesHistoryProjection) {
        let projection = try DirectHermesHistoryProjection(
            rows: rows, appID: source.id, profileID: binding.coordinate.profileID,
            source: binding.record.remoteSource, sourceOrderBase: -rows.count
        )
        var record = source
        record.items = projection.messages
        record.activityEvents = projection.activityEvents(sessionID: source.id)
        if let todos = Self.todoSnapshot(
            from: projection.tools,
            sessionID: source.id
        ), todos.supersedes(record.sessionTodos) {
            record.sessionTodos = todos
        }
        record.remoteStoredID = binding.coordinate.storedSessionID
        record.remoteSource = binding.record.remoteSource
        record.openClawMain = binding.record.openClawMain
        if record.isMainChat { record.title = "Main Chat" }
        record.hasAcceptedMessage = record.hasAcceptedMessage || rows.contains { $0.role == "user" && $0.isVisible }
        if record.updatedAt == .distantPast,
           let latest = projection.messages.compactMap(\.metadata.timestamp).max() {
            record.updatedAt = latest
        }
        return (record, projection)
    }

    /// Canonical history may contain either a legacy/direct `todo` call or the
    /// first-party `tool_call({calls:[{name:"todo_list", ...}]})` wrapper. Only
    /// the newest recognized invocation is considered: a malformed newer result
    /// is unsupported, never permission to resurrect an older list.
    private static func todoSnapshot(
        from tools: [DirectHermesHistoryToolRecord],
        sessionID: String
    ) -> SessionTodoSnapshot? {
        for tool in tools.reversed() where isTodoInvocation(tool) {
            guard let result = tool.result,
                  result.utf8.count <= 512_000,
                  let value = decodeJSON(result) else { return nil }
            let state: BighelpJSONValue
            if let response = value.object?["response"] {
                state = response
            } else {
                state = value
            }
            return SessionTodoSnapshot.native(sessionID: sessionID, state: state)
        }
        return nil
    }

    private static func isTodoInvocation(_ tool: DirectHermesHistoryToolRecord) -> Bool {
        guard let name = tool.name else { return false }
        if name == "todo" || name == "todo_list" { return true }
        guard name == "tool_call", let arguments = tool.arguments,
              arguments.utf8.count <= 1_048_576,
              let object = decodeJSON(arguments)?.object else { return false }
        let calls: [BighelpJSONValue]
        if let values = object["calls"]?.array {
            calls = values
        } else if object["name"] != nil {
            calls = [.object(object)]
        } else {
            return false
        }
        guard calls.count == 1, let call = calls.first?.object,
              let nested = call["name"]?.string else { return false }
        return nested == "todo" || nested == "todo_list"
    }

    private static func decodeJSON(_ text: String) -> BighelpJSONValue? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(BighelpJSONValue.self, from: data)
    }

    private func retainHistory(id: String, projection: DirectHermesHistoryProjection, window: HistoryWindow, bytes: Int) {
        historyCacheOrder.removeAll { $0 == id }
        historyCacheBytes[id] = nil
        while historyCacheOrder.count >= 4 || historyCacheBytes.values.reduce(0, +) + bytes > 64 * 1024 * 1024 {
            guard !historyCacheOrder.isEmpty else { break }
            let removed = historyCacheOrder.removeFirst()
            historyCacheBytes[removed] = nil
            historyWindows[removed] = nil
            historyProjections[removed] = nil
        }
        historyCacheOrder.append(id)
        historyCacheBytes[id] = bytes
        historyWindows[id] = window
        historyProjections[id] = projection
    }

    private func requireHydration(_ id: String, token: UUID, startingStoredID: String?, receivedStoredID: String) throws {
        try requireOwner()
        guard hydrationTokens[id] == token else { throw CancellationError() }
        if let current = bindings[id]?.coordinate.storedSessionID,
           startingStoredID.map({ DirectHermesSessionValidation.same(current, $0) }) != true,
           !DirectHermesSessionValidation.same(current, receivedStoredID) {
            throw DirectHermesSessionError.historyChanged
        }
    }

    private func rebinding(_ source: Binding, storedID: String) throws -> Binding {
        var binding = source
        let unchanged = source.coordinate.storedSessionID.map { DirectHermesSessionValidation.same($0, storedID) } == true
        binding.coordinate = try .init(
            owner: owner, profileID: source.coordinate.profileID, sessionID: source.record.id,
            storedSessionID: storedID, runtimeSessionID: unchanged ? source.coordinate.runtimeSessionID : nil
        )
        if !unchanged {
            binding.runtimeSessionKey = nil
            binding.ownership = nil
        }
        binding.record.remoteStoredID = storedID
        if !binding.isLiveDiscoveryOnly { binding.durability = .persisted }
        return binding
    }

    private func bindingWithRecord(_ binding: Binding, record: SessionRecord) -> Binding {
        var result = binding
        result.record = record
        if !result.isLiveDiscoveryOnly { result.durability = .persisted }
        return result
    }

    /// Takes the chat history the previous connection's client read, when it has the same sign-in.
    /// The app reconnects each time it comes back, and reading a chat's newest page again keeps the
    /// earlier pages it holds only if this client knows them (`rows(of:before:)`).
    func adoptHistory(from previous: DirectHermesSessionCatalogClient) {
        guard previous !== self, !previous.retired, !retired, previous.owner.signIn == owner.signIn,
              historyCacheOrder.isEmpty else { return }
        historyWindows = previous.historyWindows
        historyProjections = previous.historyProjections
        historyCacheOrder = previous.historyCacheOrder
        historyCacheBytes = previous.historyCacheBytes
    }

    /// The rows a chat holds from before the newest page, when that page read again starts inside
    /// what it holds: what came in since replaces the held tail, and the earlier pages it loaded stay
    /// (coming back to the app, or opening the chat again). Nil when the page doesn't line up with
    /// them: another stored session, more new rows than a page, or history that changed.
    private func rows(of window: HistoryWindow, before page: HistoryPage) throws -> [DirectHermesHistoryRow]? {
        guard DirectHermesSessionValidation.same(window.storedID, page.storedID), let first = page.rows.first,
              let start = window.rows.firstIndex(where: { $0.id == first.id }) else { return nil }
        let tail = window.rows[start...]
        guard tail.count <= page.rows.count, zip(tail, page.rows).allSatisfy({ $0.id == $1.id }),
              try sameRow(window.rows[start], first) else { return nil }
        let held = Array(window.rows[..<start])
        guard Set(held.map(\.id)).isDisjoint(with: page.rows.map(\.id)) else { return nil }
        return held
    }

    private func sameRow(_ lhs: DirectHermesHistoryRow, _ rhs: DirectHermesHistoryRow) throws -> Bool {
        guard lhs.id == rhs.id else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(BighelpJSONValue.object(lhs.raw)) == encoder.encode(BighelpJSONValue.object(rhs.raw))
    }

    func rename(_ record: SessionRecord, title: String) async throws {
        let title = try SessionTitleRules.validated(title)
        var binding = try candidate(for: record)
        guard !binding.record.isMainChat else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        if binding.isLiveDiscoveryOnly {
            // A hidden Bot Chat isn't in Hermes' saved list, only among its live chats, so after a
            // reconnect it looks unsaved here. Hermes' own row decides; a draft without one waits.
            guard let stored = binding.coordinate.storedSessionID,
                  (try? await detail(profileID: binding.coordinate.profileID, storedID: stored)) != nil else {
                throw DirectHermesSessionError.sessionNotPersisted
            }
            binding.isLiveDiscoveryOnly = false
            binding.durability = .persisted
        }
        // Hermes won't rename a hidden "Bot Chat", an agent's canonical one, so each row the rename
        // touches is unhidden first. After a compaction the live row is the newest of the chat's
        // history, not the registry's root, and is hidden too.
        let isBotChat = !usesOpenClaw && (record.isBotChat || binding.record.isBotChat)
        let profileID = binding.coordinate.profileID
        var unhidden: Set<String> = []
        if let canonical = binding.canonicalRegistryID {
            try await releaseBotChat(canonical, profileID: profileID)
            unhidden.insert(canonical)
            binding.canonicalRegistryID = nil
        }
        // Hermes titles a chat that's open on its gateway. One that isn't is opened the way chats open,
        // so the title goes to a live ID, over the same socket as everything else.
        var catalog: DirectHermesCatalogCoordinate?
        var justOpened = false
        if binding.coordinate.runtimeSessionID == nil {
            let found = try await refreshedCatalogCoordinate(for: binding)
            for row in [found.canonicalRegistryID, isBotChat ? found.rowID : nil].compactMap({ $0 })
                where unhidden.insert(row).inserted {
                try await releaseBotChat(row, profileID: profileID)
            }
            binding.catalog = found
            catalog = found
            do {
                let resolved = try await resolveSession(record)
                binding = try candidate(for: resolved.record)
                binding.catalog = found
                justOpened = true
            } catch WorkspaceClientError.unavailable(.unsupportedOperation) {
                // No socket resume on this host: the saved row is edited instead, below.
            }
        }
        let targetID: String
        if let live = binding.coordinate.runtimeSessionID {
            if isBotChat, let stored = binding.coordinate.storedSessionID, !unhidden.contains(stored) {
                try await releaseBotChat(stored, profileID: profileID)
            }
            do {
                let response = try await perform(.sessionTitle, ["session_id": .string(live), "title": .string(title)])
                guard response["pending"]?.boolean == false, response["title"]?.string == title else {
                    throw WorkspaceClientError.outcomeUnknown
                }
            } catch WorkspaceClientError.unavailable(.unsupportedOperation) {
                // A host whose socket can't title: the saved row is edited instead.
                let stored = try DirectHermesSessionValidation.string(
                    binding.coordinate.storedSessionID.map(BighelpJSONValue.string))
                let response = try await sessionEdits.update(stored, profile: profileID,
                                                             fields: ["title": .string(title)]).response
                guard response["ok"]?.boolean == true, response["title"]?.string == title else {
                    throw WorkspaceClientError.invalidResponse
                }
            }
            if !justOpened { binding = try candidate(for: try await resolveSession(record).record) }
            targetID = try DirectHermesSessionValidation.string(binding.coordinate.storedSessionID.map(BighelpJSONValue.string))
        } else {
            guard let catalog else { throw WorkspaceClientError.invalidResponse }
            targetID = catalog.rowID
            let response = try await sessionEdits.update(targetID, profile: profileID,
                                                         fields: ["title": .string(title)]).response
            guard response["ok"]?.boolean == true, response["title"]?.string == title else {
                throw WorkspaceClientError.invalidResponse
            }
        }
        let detail = try await detail(profileID: binding.coordinate.profileID, storedID: targetID)
        guard detail["title"]?.string == title else { throw WorkspaceClientError.conflict }
        binding.record.title = title
        binding.durability = .persisted
        setBinding(preservingLiveBinding(binding), for: record.id)
    }

    func setPinned(_ record: SessionRecord, pinned: Bool) async throws {
        try await setFlags(record, flags: .init(pinned: pinned))
    }

    func setUnread(_ record: SessionRecord, unread: Bool) async throws {
        try await setFlags(record, flags: .init(unread: unread))
    }

    func archive(_ record: SessionRecord) async throws {
        let target = try candidate(for: record)
        let botChat = !usesOpenClaw && target.canonicalRegistryID != nil
        // Archived and hidden, a Bot Chat is retired as Hermes Desktop retires one:
        // the agent's next Bot Chat is new, and takes over its title.
        try await setFlags(record, flags: .init(archived: true, hidden: botChat ? true : nil))
        if botChat { forgetBotChat(profileKey: DirectHermesSessionIdentity.key(target.coordinate.profileID)) }
        if let binding = bindings[record.id] {
            // Bounded: the oldest archives have long since been closed by Hermes.
            if archivedKeys.count > 1_024 { archivedKeys.removeAll() }
            archivedKeys.formUnion(identityKeys(binding))
        }
        setBinding(nil, for: record.id)
    }

    /// Chats someone archived, every agent's, newest first. A plain read: the catalog's bindings and
    /// open chats are untouched.
    func archivedChats() async throws -> [SessionArchivedChat] {
        var chats: [SessionArchivedChat] = []
        for profile in try await loadProfiles() {
            let response = try await perform(.sessionsList, [
                "profile": .string(profile.id), "limit": .integer(100), "offset": .integer(0),
                "archived": .string("only"), "order": .string("recent"),
                "exclude_sources": .string("tool,kanban,bot_room,cron"),
            ])
            guard let rows = response["sessions"]?.array, rows.count <= 100 else {
                throw WorkspaceClientError.invalidResponse
            }
            for row in rows {
                guard let object = row.object, Self.isDeliberatelyArchived(object),
                      !usesOpenClaw || object["openclaw_main"]?.boolean != true,
                      let stored = try? DirectHermesSessionValidation.string(object["id"]) else { continue }
                let title = (try? DirectHermesSessionValidation.optionalText(object["title"], maximum: 800)) ?? nil
                let preview = (try? DirectHermesSessionValidation.optionalText(object["preview"], maximum: 2_000)) ?? nil
                let source = (try? DirectHermesSessionValidation.optionalText(object["source"], maximum: 128)) ?? nil
                let lastActive = ((try? DirectHermesSessionValidation.date(object["last_active"])) ?? nil)
                    ?? ((try? DirectHermesSessionValidation.date(object["started_at"])) ?? nil)
                chats.append(SessionArchivedChat(
                    profileID: profile.id, storedID: stored,
                    title: title.flatMap { $0.isEmpty ? nil : $0 } ?? preview ?? "Chat",
                    source: source, preview: preview, lastActive: lastActive,
                    worktreeBranch: object["openclaw_worktree_branch"]?.string, isOpenClaw: usesOpenClaw))
            }
        }
        return chats.sorted { ($0.lastActive ?? .distantPast) > ($1.lastActive ?? .distantPast) }
    }

    /// Un-archives a chat, as Hermes Desktop's Restore does; the next list has it again.
    func restoreArchivedChat(_ chat: SessionArchivedChat) async throws {
        try DirectHermesSessionValidation.coordinate(chat.profileID, maximum: 128)
        try DirectHermesSessionValidation.coordinate(chat.storedID)
        let response = try await sessionEdits.setArchived(chat.storedID, profile: chat.profileID, archived: false).response
        guard response["ok"]?.boolean == true else { throw WorkspaceClientError.invalidResponse }
    }

    /// Deletes an archived chat's stored row and its transcripts. Hermes refuses while the chat is still
    /// live on its gateway ("cannot delete an active session"); that sentence reaches the person, and a
    /// row already gone counts as deleted. Nothing here re-lists the archived chat: the next
    /// Archived Chats read is the proof, and a deleted row can't come back.
    func deleteArchivedChat(_ chat: SessionArchivedChat) async throws {
        try DirectHermesSessionValidation.coordinate(chat.profileID, maximum: 128)
        try DirectHermesSessionValidation.coordinate(chat.storedID)
        let response = try await sessionEdits.delete(chat.storedID, profile: chat.profileID)
        guard response["ok"]?.boolean == true else { throw WorkspaceClientError.invalidResponse }
        let stored = DirectHermesSessionIdentity.key(chat.storedID)
        let profile = DirectHermesSessionIdentity.key(chat.profileID)
        // A chat archived on another device can still be known here.
        for (id, binding) in bindings
        where DirectHermesSessionIdentity.key(binding.coordinate.profileID) == profile && identityKeys(binding).contains(stored) {
            forgetLocalCopy(of: id)
        }
        archivedKeys.remove(stored)
    }

    /// Archived by someone (in bighelp, Hermes Desktop, the CLI…), not by Hermes' idle sweep, which marks
    /// its own `auto_archived`. A Hermes without that mark: every archive counts as deliberate.
    static func isDeliberatelyArchived(_ row: [String: BighelpJSONValue]) -> Bool {
        func flag(_ value: BighelpJSONValue?) -> Bool {
            switch value {
            case .boolean(let on)?: on
            case .integer(let number)?: number != 0
            case .number(let number)?: number != 0
            default: false
            }
        }
        return flag(row["archived"]) && !flag(row["auto_archived"])
    }

    func setFlags(_ record: SessionRecord, flags: DirectHermesSessionFlags) async throws {
        let binding = try candidate(for: record)
        if binding.record.isMainChat, flags.archived != nil || flags.hidden != nil {
            throw WorkspaceClientError.unavailable(.unsupportedOperation)
        }
        guard binding.durability == .persisted else { throw DirectHermesSessionError.sessionNotPersisted }
        let targetID = binding.canonicalRegistryID ?? binding.catalog?.lineageRootID ?? binding.anchorID
        var fields: [String: BighelpJSONValue] = [:]
        if let value = flags.archived { fields["archived"] = .boolean(value) }
        if let value = flags.hidden { fields["hidden"] = .boolean(value) }
        if let value = flags.pinned { fields["pinned"] = .boolean(value) }
        if let value = flags.unread { fields["unread"] = .boolean(value) }
        guard !fields.isEmpty else { throw WorkspaceClientError.invalidRequest }
        // Archive and hide go through the socket's own methods; pin and unread have none.
        var response: [String: BighelpJSONValue] = [:]
        var allOK = true
        func merge(_ receipt: DirectHermesSessionEditor.Receipt) {
            allOK = allOK && receipt.response["ok"]?.boolean == true
            response.merge(receipt.response) { _, new in new }
        }
        let profileID = binding.coordinate.profileID
        if let value = flags.archived { merge(try await sessionEdits.setArchived(targetID, profile: profileID, archived: value)) }
        if let value = flags.hidden { merge(try await sessionEdits.setHidden(targetID, profile: profileID, hidden: value)) }
        let dashboardOnly = fields.filter { $0.key == "pinned" || $0.key == "unread" }
        if !dashboardOnly.isEmpty { merge(try await sessionEdits.update(targetID, profile: profileID, fields: dashboardOnly)) }
        response["ok"] = .boolean(allOK)
        guard response["ok"]?.boolean == true,
              fields.allSatisfy({ response[$0.key] == $0.value }) else {
            throw WorkspaceClientError.invalidResponse
        }
        // A row's `unread` follows new activity as well as the mark (a reply can land in between), so
        // it can't confirm one: a read mark, sent each time a chat is read, needs no second request.
        let checked = fields.filter { $0.key != "unread" }
        guard !checked.isEmpty else { return }
        let current = try await detail(profileID: binding.coordinate.profileID, storedID: targetID)
        for (field, expected) in checked {
            guard try DirectHermesSessionValidation.flag(current[field]) == expected.boolean else {
                throw WorkspaceClientError.conflict
            }
        }
    }

    func delete(_ record: SessionRecord) async throws {
        _ = try candidate(for: record)
        throw DirectHermesSessionError.nativeRowDeletionOnly
    }

    @discardableResult
    func deleteNativeRow(_ record: SessionRecord) async throws -> DirectHermesNativeRowDeletionReceipt {
        let binding = try candidate(for: record)
        guard !binding.record.isMainChat else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        let catalog = try await refreshedCatalogCoordinate(for: binding)
        let response = try await sessionEdits.delete(catalog.rowID, profile: binding.coordinate.profileID)
        guard response["ok"]?.boolean == true,
              response["already_absent"] == nil || response["already_absent"]?.boolean != nil else {
            throw WorkspaceClientError.invalidResponse
        }
        forgetLocalCopy(of: record.id)
        return .init(owner: owner, profileID: binding.coordinate.profileID, rowID: catalog.rowID,
                     alreadyAbsent: response["already_absent"]?.boolean == true)
    }

    /// Drops what this client holds for a chat Hermes no longer has.
    private func forgetLocalCopy(of id: String) {
        setBinding(nil, for: id)
        historyWindows[id] = nil
        historyProjections[id] = nil
        historyCacheOrder.removeAll { $0 == id }
        historyCacheBytes[id] = nil
        hydrationTokens[id] = nil
    }

    private func perform(_ operation: WorkspaceOperation, _ payload: [String: BighelpJSONValue]) async throws -> [String: BighelpJSONValue] {
        try requireOwner()
        let response = try await workspace.perform(operation, payload: payload, owner: owner)
        try requireOwner()
        return response
    }

    private func requireOwner() throws {
        try Task.checkCancellation()
        guard !retired, let current = currentOwner(), let transportOwner = workspace.owner,
              current == owner, transportOwner == owner,
              current.cacheScopeID == owner.cacheScopeID, transportOwner.cacheScopeID == owner.cacheScopeID else {
            throw WorkspaceClientError.ownerChanged
        }
    }

    private func loadProfiles() async throws -> [Profile] {
        // With the agents' sessions: only then does Hermes name each agent's Bot Chat (`canonical_session`),
        // which the chat list adds (`canonicalBotChat`). Without them every refresh dropped the saved Bot
        // Chat, and the first tap on a bot after launch waited on a full lookup. Hermes caches them.
        let response = try await perform(.profilesList, ["include_sessions": .boolean(true)])
        guard let rows = response["profiles"]?.array, rows.count <= 512 else {
            throw WorkspaceClientError.invalidResponse
        }
        var loaded: [Profile] = []
        var map: [String: Profile] = [:]
        for row in rows {
            guard let object = row.object else { throw WorkspaceClientError.invalidResponse }
            let id = try DirectHermesSessionValidation.string(object["name"], maximum: 128)
            let key = DirectHermesSessionIdentity.key(id)
            guard map[key] == nil else { throw WorkspaceClientError.invalidResponse }
            let label = try DirectHermesSessionValidation.optionalText(object["display_name"], maximum: 800)
            let canonical = try registryValue(object["canonical_session"], profileID: id)
            let profile = Profile(id: id, displayName: label.flatMap { $0.isEmpty ? nil : $0 } ?? id, canonical: canonical)
            loaded.append(profile)
            map[key] = profile
            if usesOpenClaw || canonical != nil { canonicalIDs[key] = canonical }
        }
        profiles = map
        return loaded
    }

    /// The profile this owner's catalog already loaded (the agent list and every chat list read it),
    /// else read from the host. Opening a chat asked the host for every agent again, one more round
    /// trip before the chat could take a message. Canonical registry resolution keeps its fresh read.
    private func knownProfile(_ profileID: String) async throws -> Profile {
        if let cached = profiles[DirectHermesSessionIdentity.key(profileID)] { return cached }
        return try await requireProfile(profileID)
    }

    private func requireProfile(_ profileID: String) async throws -> Profile {
        try DirectHermesSessionValidation.coordinate(profileID, maximum: 128)
        let loaded = try await loadProfiles()
        guard let profile = loaded.first(where: { DirectHermesSessionValidation.same($0.id, profileID) }) else {
            throw WorkspaceClientError.invalidRequest
        }
        return profile
    }

    private func registryValue(_ value: BighelpJSONValue?, profileID: String) throws -> Registry? {
        guard let value, value != .null else { return nil }
        guard let row = value.object else { throw WorkspaceClientError.invalidResponse }
        let id = try DirectHermesSessionValidation.string(row["id"])
        let resolved = try DirectHermesSessionValidation.optionalText(row["resolved_id"], maximum: 512)
        if let resolved { try DirectHermesSessionValidation.coordinate(resolved) }
        if usesOpenClaw {
            guard row["openclaw_main"]?.boolean == true, let profile = row["profile"]?.string,
                  DirectHermesSessionValidation.same(profile, profileID),
                  resolved.map({ DirectHermesSessionValidation.same($0, id) }) ?? true else {
                throw WorkspaceClientError.invalidResponse
            }
        }
        let startedAt = try positiveDate(row["started_at"])
        let lastActive = try positiveDate(row["last_active"] ?? row["last_activity_at"])
        let preview = HermesUserMessageDisplay.preview(
            try DirectHermesSessionValidation.optionalText(row["preview"], maximum: 64 * 1024) ?? ""
        )
        let messageCount = try optionalCount(row["message_count"])
        let liveMessageCount = try optionalCount(row["live_message_count"])
        let source = try DirectHermesSessionValidation.optionalText(row["source"], maximum: 128)
        return Registry(
            id: id,
            resolvedID: resolved,
            startedAt: startedAt,
            lastActive: lastActive,
            preview: preview,
            messageCount: messageCount,
            liveMessageCount: liveMessageCount,
            source: source
        )
    }

    private func positiveDate(_ value: BighelpJSONValue?) throws -> Date? {
        guard let date = try DirectHermesSessionValidation.date(value), date.timeIntervalSince1970 > 0 else {
            return nil
        }
        return date
    }

    private func optionalCount(_ value: BighelpJSONValue?) throws -> Int? {
        guard let value, value != .null else { return nil }
        guard let parsed = value.integer, parsed >= 0 else { throw WorkspaceClientError.invalidResponse }
        return parsed
    }

    private func registry(profileID: String) async throws -> Registry? {
        let selector: [String: BighelpJSONValue] = usesOpenClaw
            ? ["profile": .string(profileID), "openclaw_main": .boolean(true)]
            : ["profile": .string(profileID), "title": .string("Bot Chat"),
               "include_hidden": .boolean(true), "limit": .integer(200)]
        let response = try await perform(.nativeSessionList, selector)
        guard let rows = response["sessions"]?.array, rows.count <= 1 else {
            throw WorkspaceClientError.invalidResponse
        }
        guard let value = rows.first else { return nil }
        guard usesOpenClaw || value.object?["title"]?.string == "Bot Chat" else {
            throw WorkspaceClientError.invalidResponse
        }
        return try registryValue(value, profileID: profileID)
    }

    /// The agent's Bot Chat, made by Hermes itself through the plugin (`native-bot-chat-v1`): Hermes'
    /// own native chat, the kind its delivery from other agents adopts. A Bot Chat the app makes over
    /// its socket is one Hermes can't adopt, so the first message another agent sent the agent moved it
    /// aside, renamed `Bot Chat (bighelp <id>)`, and started a fresh one without its context. The
    /// creation's intent ID is the retry key, so a lost reply never makes two. Nil when the plugin
    /// doesn't have the route yet: the socket makes it as before.
    private func hermesMadeBotChat(_ creation: DirectHermesSessionCreationState,
                                   profile: Profile) async throws -> DirectHermesResolvedSession? {
        var state = creation
        try persistBeforeDispatch(state)
        let response: [String: BighelpJSONValue]
        do {
            response = try await perform(.botChatCreate, [
                "profile": .string(profile.id), "idempotencyKey": .string(state.intentID.lowercased()),
            ])
        } catch WorkspaceClientError.unavailable(.unsupportedOperation) {
            return nil
        } catch WorkspaceClientError.unavailable(.pluginRequired) {
            return nil
        } catch WorkspaceClientError.rejected(code: "bot_chat_gateway_unavailable", _) {
            // The agent's own gateway couldn't start, and nothing was made: chatting matters more, so the
            // socket makes it as before (one Hermes may still replace when another agent writes).
            return nil
        }
        guard response["ok"]?.boolean == true else { throw WorkspaceClientError.invalidResponse }
        let stored = try DirectHermesSessionValidation.string(response["storedSessionId"])
        try DirectHermesSessionValidation.coordinate(stored)
        let registered = Registry(id: stored, resolvedID: nil)
        canonicalIDs[DirectHermesSessionIdentity.key(profile.id)] = registered
        let resolved = try await openRegistry(registered, profile: profile)
        // Resolved by its registry ID, as a Bot Chat found there is: a stored ID without a runtime ID
        // is a record the next connection refuses.
        state.phase = .canonicalResolved
        state.canonicalRegistryID = stored
        try retain(state)
        return resolved
    }

    /// The chat holding the title "Bot Chat" when Hermes refused it to a new one (4022):
    /// Hermes finds it by name on resume, as `hermes -c "Bot Chat"` does, even one its
    /// list doesn't show. Nil when the agent has none (4007).
    private func resumeCanonicalByTitle(profile: Profile) async throws -> DirectHermesResolvedSession? {
        let receipt: (response: [String: BighelpJSONValue], epoch: String?)
        do {
            receipt = try await resume(profileID: profile.id, storedID: "Bot Chat")
        } catch WorkspaceClientError.rejected(code: "4007", _) {
            return nil
        }
        let stored = try DirectHermesSessionValidation.string(
            receipt.response["session_key"] ?? receipt.response["stored_session_id"] ?? receipt.response["resumed"]
        )
        try DirectHermesSessionValidation.coordinate(stored)
        let canonical = Registry(id: stored, resolvedID: nil)
        canonicalIDs[DirectHermesSessionIdentity.key(profile.id)] = canonical
        return try await openRegistry(canonical, profile: profile, receipt: receipt)
    }

    private func openRegistry(_ registry: Registry, profile: Profile,
                              receipt resumed: (response: [String: BighelpJSONValue], epoch: String?)? = nil)
        async throws -> DirectHermesResolvedSession {
        let appID = try DirectHermesSessionIdentity.appID(owner: owner, profileID: profile.id, anchorID: registry.id)
        if !usesOpenClaw, resumed == nil, let current = bindings[appID], current.coordinate.runtimeSessionID != nil {
            return try await resolveSession(current.record)
        }
        let record = try canonicalRecord(profile: profile, canonical: registry, existing: bindings[appID]?.record)
        let candidate = try Binding(
            coordinate: WorkspaceSessionCoordinate(owner: owner, profileID: profile.id, sessionID: appID,
                                                   storedSessionID: registry.resolvedID ?? registry.id, runtimeSessionID: nil),
            anchorID: registry.id, record: record, durability: .persisted, cwd: nil,
            canonicalRegistryID: registry.id
        )
        let receipt: (response: [String: BighelpJSONValue], epoch: String?)
        if let resumed { receipt = resumed } else { receipt = try await resume(profileID: profile.id, storedID: registry.id) }
        let binding = try attachedBinding(receipt.response, original: candidate, profile: profile, receiptEpoch: receipt.epoch)
        guard !usesOpenClaw || binding.record.isMainChat else { throw WorkspaceClientError.invalidResponse }
        setBinding(binding, for: appID)
        return descriptor(binding)
    }

    private func resume(profileID: String, storedID: String) async throws
        -> (response: [String: BighelpJSONValue], epoch: String?) {
        var epoch: String?
        let value = try await DirectHermesReleaseContract.resume(
            profile: profileID,
            storedID: storedID,
            closeOnDisconnect: nil,
            request: { parameters in
                let receipt = try await performReceipt(.sessionResume, parameters)
                epoch = receipt.epoch
                return .object(receipt.response)
            }
        )
        guard let response = value.object else { throw WorkspaceClientError.invalidResponse }
        return (response, epoch)
    }

    private func candidate(for record: SessionRecord) throws -> Binding {
        try requireOwner()
        let decoded = try DirectHermesSessionIdentity.decode(record.id, owner: owner)
        guard record.kind == .direct, record.agentIDs.count == 1,
              DirectHermesSessionValidation.same(record.agentIDs[0], decoded.profileID) else {
            throw WorkspaceClientError.invalidRequest
        }
        if var known = bindings[record.id] {
            let nativeSource = known.record.remoteSource
            let main = known.record.openClawMain
            known.record = record
            known.record.openClawMain = main ?? record.openClawMain
            known.record.remoteStoredID = known.coordinate.storedSessionID
            known.record.remoteSource = nativeSource
            return hasOwnership(known) ? known : removingLiveBinding(known)
        }
        var record = record
        record.remoteStoredID = decoded.anchorID
        let creation = creations[DirectHermesSessionIdentity.key(decoded.profileID)]
        let knownDraft = creation?.purpose == .ordinary
            && creation?.storedSessionID.map({ DirectHermesSessionValidation.same($0, decoded.anchorID) }) == true
        return try Binding(
            coordinate: WorkspaceSessionCoordinate(owner: owner, profileID: decoded.profileID, sessionID: record.id,
                                                   storedSessionID: decoded.anchorID, runtimeSessionID: nil),
            anchorID: decoded.anchorID, record: record, durability: knownDraft ? .draft : .persisted,
            cwd: nil, canonicalRegistryID: nil,
            isLiveDiscoveryOnly: !knownDraft && record.remoteSource == nil
        )
    }

    private func attachedBinding(_ response: [String: BighelpJSONValue], original: Binding, profile: Profile,
                                 expectedRuntime: String? = nil, receiptEpoch: String?) throws -> Binding {
        let runtime = try DirectHermesSessionValidation.string(response["session_id"])
        if let expectedRuntime, !DirectHermesSessionValidation.same(runtime, expectedRuntime) {
            throw WorkspaceClientError.invalidResponse
        }
        let stored = try DirectHermesSessionValidation.string(response["session_key"] ?? response["stored_session_id"] ?? response["resumed"])
        for key in ["session_key", "stored_session_id", "resumed"] {
            if let value = response[key] {
                let id = try DirectHermesSessionValidation.string(value)
                guard DirectHermesSessionValidation.same(id, stored) else { throw WorkspaceClientError.invalidResponse }
            }
        }
        guard let info = response["info"]?.object else { throw WorkspaceClientError.invalidResponse }
        if let returnedProfile = info["profile_name"] {
            let returned = try DirectHermesSessionValidation.string(returnedProfile, maximum: 128)
            guard DirectHermesSessionValidation.same(returned, profile.id) else { throw WorkspaceClientError.invalidResponse }
        }
        if let infoStored = info["stored_session_id"] {
            guard DirectHermesSessionValidation.same(try DirectHermesSessionValidation.string(infoStored), stored) else {
                throw WorkspaceClientError.invalidResponse
            }
        }
        let responseSource = try DirectHermesSessionValidation.optionalText(response["source"], maximum: 128)
        let infoSource = try DirectHermesSessionValidation.optionalText(info["source"], maximum: 128)
        if responseSource == "" || infoSource == "" { throw WorkspaceClientError.invalidResponse }
        if let responseSource, let infoSource,
           !DirectHermesIdentity.sameSessionSource(responseSource, infoSource) {
            throw WorkspaceClientError.invalidResponse
        }
        if let source = responseSource ?? infoSource, let prior = original.record.remoteSource,
           !DirectHermesIdentity.sameSessionSource(prior, source) {
            throw WorkspaceClientError.invalidResponse
        }
        if expectedRuntime != nil {
            // ID-only activation cannot use REST or an old guessed binding to
            // fill a missing profile echo. Its prior evidence must still match.
            guard hasOwnership(original), original.ownership?.epoch == receiptEpoch,
                  bindings[original.record.id]?.ownership?.revision == original.ownership?.revision,
                  original.runtimeSessionKey.map({ DirectHermesSessionValidation.same($0, stored) }) == true else {
                throw WorkspaceClientError.invalidResponse
            }
        }
        var binding = original
        if usesOpenClaw {
            guard DirectHermesSessionValidation.same(stored, original.anchorID),
                  DirectHermesSessionValidation.same(runtime, stored),
                  info["profile_name"] != nil else { throw WorkspaceClientError.invalidResponse }
            binding.record.openClawMain = info["openclaw_main"]?.boolean == true
            if binding.record.isMainChat { binding.record.title = "Main Chat" }
        }
        binding.coordinate = try .init(owner: owner, profileID: profile.id, sessionID: original.record.id,
                                       storedSessionID: stored, runtimeSessionID: runtime)
        binding.runtimeSessionKey = stored
        binding.ownership = .init(runtimeID: runtime, sessionKey: stored, profileID: profile.id,
                                  epoch: receiptEpoch, isReceipt: true)
        binding.record.remoteStoredID = stored
        if let source = responseSource ?? infoSource { binding.record.remoteSource = source }
        if let runningValue = response["running"] {
            guard let running = runningValue.boolean else { throw WorkspaceClientError.invalidResponse }
            binding.record.isActive = running
        }
        if info["lazy"]?.boolean != true, let model = info["model"]?.string, !model.isEmpty {
            _ = try DirectHermesSessionValidation.text(model, maximum: 512, allowsEmpty: false)
            let provider = try DirectHermesSessionValidation.optionalText(info["provider"], maximum: 128)
            binding.record.sessionRuntime = .init(model: model, provider: provider, observedAt: now())
        }
        binding.cwd = try DirectHermesSessionValidation.optionalText(info["cwd"], maximum: 4096)
        return binding
    }

    private func catalogBinding(_ value: [String: BighelpJSONValue], profile: Profile) throws -> Binding {
        let id = try DirectHermesSessionValidation.string(value["id"])
        guard let returnedProfile = value["profile"]?.string,
              DirectHermesSessionValidation.same(returnedProfile, profile.id) else {
            throw WorkspaceClientError.invalidResponse
        }
        let lineageRoot = try DirectHermesSessionValidation.optionalText(value["_lineage_root_id"], maximum: 512)
        if let lineageRoot { try DirectHermesSessionValidation.coordinate(lineageRoot) }
        let lineage: [String]?
        if let raw = value["_lineage_ids"], raw != .null {
            guard let values = raw.array, values.count <= 10_000 else { throw WorkspaceClientError.invalidResponse }
            let ids = try values.map { try DirectHermesSessionValidation.string($0) }
            guard Set(ids.map(DirectHermesSessionIdentity.key)).count == ids.count,
                  ids.contains(where: { DirectHermesSessionValidation.same($0, id) }),
                  lineageRoot.map({ root in ids.contains { DirectHermesSessionValidation.same($0, root) } }) ?? true else {
                throw WorkspaceClientError.invalidResponse
            }
            lineage = ids
        } else {
            lineage = nil
        }
        let openClawMain: Bool? = usesOpenClaw ? value["openclaw_main"]?.boolean == true : nil
        let matchesCanonical: Bool
        let anchor: String
        if let openClawMain {
            guard lineageRoot.map({ DirectHermesSessionValidation.same($0, id) }) ?? true,
                  lineage == nil || lineage?.count == 1 else { throw WorkspaceClientError.invalidResponse }
            matchesCanonical = openClawMain
            anchor = id
        } else {
            matchesCanonical = profile.canonical.map { canonical in
                DirectHermesSessionValidation.same(canonical.id, id)
                    || canonical.resolvedID.map { DirectHermesSessionValidation.same($0, id) } == true
                    || lineageRoot.map { DirectHermesSessionValidation.same($0, canonical.id) } == true
                    || lineage?.contains(where: { DirectHermesSessionValidation.same($0, canonical.id) }) == true
            } ?? false
            anchor = matchesCanonical ? (profile.canonical?.id ?? id) : (lineageRoot ?? id)
        }
        let appID = try DirectHermesSessionIdentity.appID(owner: owner, profileID: profile.id, anchorID: anchor)
        guard let started = try DirectHermesSessionValidation.date(value["started_at"]) else {
            throw WorkspaceClientError.invalidResponse
        }
        let updated = try DirectHermesSessionValidation.date(value["last_active"] ?? value["last_activity_at"]) ?? started
        let source = try DirectHermesSessionValidation.optionalText(value["source"], maximum: 128)
        let title = try DirectHermesSessionValidation.optionalText(value["title"], maximum: 4096) ?? ""
        let preview = HermesUserMessageDisplay.preview(
            try DirectHermesSessionValidation.optionalText(value["preview"], maximum: 64 * 1024) ?? ""
        )
        let count: Int
        if let rawCount = value["message_count"], rawCount != .null {
            guard let parsed = rawCount.integer else { throw WorkspaceClientError.invalidResponse }
            count = parsed
        } else {
            count = 0
        }
        guard count >= 0 else { throw WorkspaceClientError.invalidResponse }
        // Hermes renames an app-created Bot Chat to `Bot Chat (<source> <id>)` when another agent
        // delivers into that agent's chat, and starts a fresh one. Show the kept chat as an ordinary
        // chat, as after New Bot Chat. Display only: the host title is never written back.
        let setAside = !usesOpenClaw && !matchesCanonical
            && DirectHermesIdentity.sameSessionSource(source, "bighelp")
            && SessionRecord.isDisplacedBotChatTitle(title)
        let shownTitle = setAside ? SessionRecord.retiredBotChatTitle(at: updated) : (title.isEmpty ? "Untitled" : title)
        var record = SessionRecord(
            id: appID, kind: .direct, agentIDs: [profile.id], title: openClawMain == true ? "Main Chat" : shownTitle,
            remoteStoredID: id, remoteSource: source, openClawMain: openClawMain,
            isPinned: try DirectHermesSessionValidation.flag(value["pinned"]) ?? false,
            // A host whose rows don't say keeps no read state; one that says it oddly is read as not saying.
            isUnread: try? DirectHermesSessionValidation.flag(value["unread"]),
            createdAt: started, updatedAt: updated, hasAcceptedMessage: count > 0
        )
        record.catalogPreview = preview
        return try Binding(
            coordinate: WorkspaceSessionCoordinate(owner: owner, profileID: profile.id, sessionID: appID,
                                                   storedSessionID: id, runtimeSessionID: nil),
            anchorID: anchor, record: record, durability: .persisted,
            cwd: DirectHermesSessionValidation.optionalText(value["cwd"], maximum: 4096),
            canonicalRegistryID: matchesCanonical ? anchor : nil,
            catalog: .init(owner: owner, profileID: profile.id, rowID: id, lineageRootID: lineageRoot,
                           lineageIDs: lineage, canonicalRegistryID: matchesCanonical ? anchor : nil)
        )
    }

    private func coalescingSavedBinding(
        _ incoming: Binding,
        claimedRetainedVisibleIDs: inout Set<String>
    ) throws -> Binding {
        let matches = anchorIndex().bindings(anchoredIn: storedIdentities(of: incoming)).filter { current in
            current.record.id != incoming.record.id
                && DirectHermesSessionValidation.same(
                    current.coordinate.profileID,
                    incoming.coordinate.profileID
                )
        }
        guard matches.count <= 1 else { throw WorkspaceClientError.invalidResponse }
        guard let current = matches.first else { return incoming }
        guard claimedRetainedVisibleIDs.insert(current.record.id).inserted else {
            throw WorkspaceClientError.invalidResponse
        }

        // The app identity is an owner/profile/lineage anchor. When a live-only
        // session first appears in REST under another exact lineage member,
        // retain that already visible identity so mounted drafts and history
        // reconcile into the durable metadata row instead of changing routes.
        var adopted = incoming
        var record = current.record
        record.remoteStoredID = incoming.record.remoteStoredID
        record.remoteSource = incoming.record.remoteSource
        record.openClawMain = incoming.record.openClawMain
        record.workspaceID = incoming.record.workspaceID
        record.workspaceName = incoming.record.workspaceName
        record.title = incoming.record.title
        record.catalogPreview = incoming.record.catalogPreview
        record.isPinned = incoming.record.isPinned
        record.isUnread = incoming.record.isUnread
        record.isActive = hasOwnership(current) && current.record.isActive
        // The host's saved last activity, unless a reply is still coming in here.
        record.updatedAt = record.isActive ? max(current.record.updatedAt, incoming.record.updatedAt)
            : incoming.record.updatedAt
        record.hasAcceptedMessage = current.record.hasAcceptedMessage || incoming.record.hasAcceptedMessage
        adopted.record = record
        adopted.coordinate = try .init(
            owner: owner,
            profileID: incoming.coordinate.profileID,
            sessionID: current.record.id,
            storedSessionID: incoming.coordinate.storedSessionID,
            runtimeSessionID: hasOwnership(current) ? current.coordinate.runtimeSessionID : nil
        )
        if hasOwnership(current) {
            adopted.runtimeSessionKey = current.runtimeSessionKey
            adopted.ownership = current.ownership
        }
        return adopted
    }

    private func hasOwnership(_ binding: Binding) -> Bool {
        guard binding.coordinate.owner == owner, let proof = binding.ownership,
              let runtime = binding.coordinate.runtimeSessionID,
              let key = binding.runtimeSessionKey,
              DirectHermesSessionValidation.same(proof.runtimeID, runtime),
              DirectHermesSessionValidation.same(proof.sessionKey, key),
              DirectHermesSessionValidation.same(proof.profileID, binding.coordinate.profileID) else { return false }
        return proof.epoch == replayEpoch && (proof.epoch != nil || proof.isReceipt)
    }

    private func removingLiveBinding(_ original: Binding) -> Binding {
        var value = original
        // All coordinates are validated at construction; removing the optional
        // runtime cannot invalidate any of their unchanged stored fields.
        if original.coordinate.runtimeSessionID != nil {
            value.coordinate = try! .init(owner: original.coordinate.owner,
                                          profileID: original.coordinate.profileID,
                                          sessionID: original.coordinate.sessionID,
                                          storedSessionID: original.coordinate.storedSessionID,
                                          runtimeSessionID: nil)
        }
        value.runtimeSessionKey = nil
        value.ownership = nil
        value.record.isActive = false
        return value
    }

    /// Metadata writes do not invalidate discovery; both positive proof changes
    /// and revocations do. The ticket is bounded, with no lifetime tombstones.
    private func setBinding(_ binding: Binding?, for id: String) {
        let current = bindings[id]
        if current?.ownership?.revision != binding?.ownership?.revision
            || current?.coordinate != binding?.coordinate {
            ownershipRevision = UUID()
        }
        let coordinateChanged = coordinate(of: current) != coordinate(of: binding)
        bindings[id] = binding
        if coordinateChanged { coordinateAvailability.changed() }
        bindingsVersion += 1
        anchorIndexCache = nil
    }

    private func setBindings(_ next: [String: Binding]) {
        if bindings.count != next.count || bindings.contains(where: { id, current in
            current.ownership?.revision != next[id]?.ownership?.revision
                || current.coordinate != next[id]?.coordinate
        }) {
            ownershipRevision = UUID()
        }
        let coordinateChanged = bindings.count != next.count || bindings.contains { id, current in
            coordinate(of: current) != coordinate(of: next[id])
        }
        bindings = next
        if coordinateChanged { coordinateAvailability.changed() }
        bindingsVersion += 1
        anchorIndexCache = nil
    }

    /// Thousands of saved rows made the per-row lineage match quadratic; the index is
    /// rebuilt only after the bindings change.
    private func anchorIndex() -> BindingAnchorIndex {
        if let cache = anchorIndexCache, cache.version == bindingsVersion { return cache.index }
        let index = BindingAnchorIndex(bindings.values)
        anchorIndexCache = (bindingsVersion, index)
        return index
    }

    private func observeReplayEpoch(_ epoch: String) {
        if let prior = replayEpoch, !DirectHermesSessionValidation.same(prior, epoch) {
            ownershipRevision = UUID()
        }
        replayEpoch = epoch
        for (id, binding) in bindings where binding.ownership != nil && binding.ownership?.epoch != epoch {
            setBinding(removingLiveBinding(binding), for: id)
        }
    }

    /// session.events.since accepts the empty session key and returns an empty
    /// ring plus the process epoch. It does not look up/attach/build a session.
    /// Never dispatch this data, its open_requests, or advance chat cursors.
    private func readReplayEpoch(token: UUID? = nil, ownershipTicket: UUID? = nil) async throws -> String {
        let response = try await perform(.sessionEvents, ["session_id": .string(""), "last_seen": .integer(0)])
        if let token, listToken != token { throw CancellationError() }
        if let ownershipTicket, ownershipRevision != ownershipTicket { throw StaleOwnershipDiscovery() }
        guard response["events"]?.array?.isEmpty == true,
              response["count"]?.integer == 0, response["latest_seq"]?.integer == 0,
              response["truncated"]?.boolean == false, response["open_requests"]?.array != nil else {
            throw WorkspaceClientError.invalidResponse
        }
        let epoch = try DirectHermesSessionValidation.string(response["epoch"])
        observeReplayEpoch(epoch)
        return epoch
    }

    private func optionalReplayEpoch() async throws -> String? {
        do { return try await readReplayEpoch() }
        catch is CancellationError { throw CancellationError() }
        catch WorkspaceClientError.ownerChanged { throw WorkspaceClientError.ownerChanged }
        catch { return nil }
    }

    /// Receipts remain explicit operation results, never inferred from a REST
    /// match. Epoch-less receipts are usable for that attachment, but cannot
    /// establish fresh catalog discovery after an epoch becomes known.
    private func performReceipt(_ operation: WorkspaceOperation, _ payload: [String: BighelpJSONValue],
                                expectedOwnership: RuntimeOwnership? = nil) async throws
        -> (response: [String: BighelpJSONValue], epoch: String?) {
        let before = try await optionalReplayEpoch()
        let context = expectedOwnership?.epoch ?? before ?? replayEpoch
        try validateReceiptContext([context, expectedOwnership?.epoch, before, replayEpoch], expectedOwnership)
        let response = try await perform(operation, payload)
        let after = try await optionalReplayEpoch()
        try validateReceiptContext([context, expectedOwnership?.epoch, before, after, replayEpoch], expectedOwnership)
        return (response, after ?? before ?? expectedOwnership?.epoch ?? context)
    }

    private func validateReceiptContext(_ observations: [String?], _ expected: RuntimeOwnership?) throws {
        let known = observations.compactMap { $0 }
        if let first = known.first, !known.allSatisfy({ DirectHermesSessionValidation.same(first, $0) }) {
            throw WorkspaceClientError.invalidResponse
        }
        if let expected, !bindings.values.contains(where: {
            $0.ownership?.revision == expected.revision && hasOwnership($0)
        }) { throw WorkspaceClientError.invalidResponse }
    }

    private func requireDiscovery(_ token: UUID, _ ownershipTicket: UUID) throws {
        try requireOwner()
        guard listToken == token else { throw CancellationError() }
        guard ownershipRevision == ownershipTicket else { throw StaleOwnershipDiscovery() }
    }

    private func discoverActiveSessions(profiles: [Profile], token: UUID,
                                        ownershipTicket: UUID) async throws -> [OwnedActiveSession] {
        try requireDiscovery(token, ownershipTicket)
        let epoch = try await readReplayEpoch(token: token, ownershipTicket: ownershipTicket)
        try requireDiscovery(token, ownershipTicket)
        let active = try DirectHermesActiveSessionsDecoder.decode(try await perform(.nativeSessionActiveList, [:]))
        try requireDiscovery(token, ownershipTicket)
        let allowed = Set(profiles.map { DirectHermesSessionIdentity.key($0.id) })
        var proven: [OwnedActiveSession] = []
        var needsInventoryFence = false
        var replayReads = 0
        for item in active {
            let retained = bindings.values.filter {
                hasOwnership($0) && $0.ownership?.epoch == epoch
                    && $0.coordinate.runtimeSessionID.map { DirectHermesSessionValidation.same($0, item.runtimeID) } == true
            }
            guard retained.count <= 1 else { throw WorkspaceClientError.invalidResponse }
            if let current = retained.first, let proof = current.ownership {
                if DirectHermesSessionValidation.same(proof.sessionKey, item.sessionKey),
                   allowed.contains(DirectHermesSessionIdentity.key(proof.profileID)) {
                    proven.append(.init(item: item, ownership: proof))
                } else {
                    // An observed handle/key replacement invalidates the old
                    // proof. Do not guess a compression/lineage transition.
                    setBinding(removingLiveBinding(current), for: current.record.id)
                    throw StaleOwnershipDiscovery()
                }
                continue
            }
            // Stock replay retains at most 64 rings. Bound optional catalog
            // enrichment even if the process advertises many live handles.
            guard replayReads < 64 else { continue }
            replayReads += 1
            do {
                let response = try await perform(.sessionEvents, [
                    "session_id": .string(item.runtimeID), "last_seen": .integer(0),
                ])
                try requireDiscovery(token, ownershipTicket)
                if let returnedEpoch = response["epoch"]?.string,
                   !DirectHermesSessionValidation.same(returnedEpoch, epoch) {
                    _ = try await readReplayEpoch(token: token, ownershipTicket: ownershipTicket)
                    throw StaleOwnershipDiscovery()
                }
                if let proof = try replayOwnership(response, item: item, epoch: epoch, allowed: allowed) {
                    proven.append(.init(item: item, ownership: proof))
                    needsInventoryFence = true
                }
            } catch is CancellationError { throw CancellationError() }
            catch WorkspaceClientError.ownerChanged { throw WorkspaceClientError.ownerChanged }
            catch is StaleOwnershipDiscovery { throw StaleOwnershipDiscovery() }
            catch WorkspaceClientError.transportUnavailable { throw WorkspaceClientError.transportUnavailable }
            catch { continue } // Missing proof is not missing saved history.
        }
        if needsInventoryFence {
            let final = try DirectHermesActiveSessionsDecoder.decode(try await perform(.nativeSessionActiveList, [:]))
            try requireDiscovery(token, ownershipTicket)
            proven = proven.compactMap { candidate in
                guard let item = final.first(where: {
                    DirectHermesSessionValidation.same($0.runtimeID, candidate.item.runtimeID)
                        && DirectHermesSessionValidation.same($0.sessionKey, candidate.item.sessionKey)
                }) else { return nil }
                return .init(item: item, ownership: candidate.ownership)
            }
        }
        let finalEpoch = try await readReplayEpoch(token: token, ownershipTicket: ownershipTicket)
        try requireDiscovery(token, ownershipTicket)
        guard DirectHermesSessionValidation.same(epoch, finalEpoch) else { return [] }
        return proven
    }

    private func replayOwnership(_ response: [String: BighelpJSONValue], item: DirectHermesActiveSessionItem,
                                 epoch: String, allowed: Set<String>) throws -> RuntimeOwnership? {
        guard response["epoch"]?.string.map({ DirectHermesSessionValidation.same($0, epoch) }) == true,
              response["truncated"]?.boolean == false,
              let events = response["events"]?.array, events.count <= 512,
              response["count"]?.integer == events.count,
              response["latest_seq"]?.integer == events.count,
              let requests = response["open_requests"]?.array, requests.count <= 512 else {
            throw WorkspaceClientError.invalidResponse
        }
        var profile: String?
        for (index, value) in events.enumerated() {
            guard let event = value.object, event["seq"]?.integer == index + 1,
                  event["session_id"]?.string.map({ DirectHermesSessionValidation.same($0, item.runtimeID) }) == true,
                  let type = event["type"]?.string, !type.isEmpty,
                  let payload = event["payload"]?.object else { throw WorkspaceClientError.invalidResponse }
            if type == "session.reclaimed" { return nil }
            guard type == "session.info" else { continue }
            let returnedProfile = try DirectHermesSessionValidation.string(payload["profile_name"], maximum: 128)
            let stored = try DirectHermesSessionValidation.string(payload["stored_session_id"])
            guard allowed.contains(DirectHermesSessionIdentity.key(returnedProfile)),
                  DirectHermesSessionValidation.same(stored, item.sessionKey),
                  profile.map({ DirectHermesSessionValidation.same($0, returnedProfile) }) ?? true else { return nil }
            profile = returnedProfile
        }
        guard let profile else { return nil }
        return .init(runtimeID: item.runtimeID, sessionKey: item.sessionKey,
                     profileID: profile, epoch: epoch, isReceipt: false)
    }

    private func overlayActiveSessions(
        _ active: [OwnedActiveSession],
        profile: Profile,
        bindings profileBindings: inout [Binding]
    ) throws {
        var claimedVisibleIDs = Set<String>()
        for owned in active {
            let item = owned.item
            guard DirectHermesSessionValidation.same(owned.ownership.profileID, profile.id) else {
                throw WorkspaceClientError.invalidResponse
            }
            let savedMatches = profileBindings.indices.filter {
                binding(profileBindings[$0], containsStoredIdentity: item.sessionKey)
            }
            guard savedMatches.count <= 1 else { throw WorkspaceClientError.invalidResponse }
            if savedMatches.isEmpty, archivedKeys.contains(DirectHermesSessionIdentity.key(item.sessionKey)) { continue }

            var index = savedMatches.first
            if index == nil {
                let retainedMatches = bindings.values.filter { current in
                    DirectHermesSessionValidation.same(current.coordinate.profileID, profile.id)
                        && binding(current, containsStoredIdentity: item.sessionKey)
                }
                guard retainedMatches.count <= 1 else { throw WorkspaceClientError.invalidResponse }
                if let retained = retainedMatches.first,
                   item.status.hasActiveWork || (hasOwnership(retained) && retained.ownership?.isReceipt == true) {
                    profileBindings.append(retained)
                    index = profileBindings.indices.last
                }
            }

            if let index {
                var matched = profileBindings[index]
                guard claimedVisibleIDs.insert(matched.record.id).inserted else {
                    throw WorkspaceClientError.invalidResponse
                }
                matched.coordinate = try .init(
                    owner: owner,
                    profileID: profile.id,
                    sessionID: matched.record.id,
                    storedSessionID: matched.coordinate.storedSessionID ?? item.sessionKey,
                    runtimeSessionID: item.runtimeID
                )
                matched.runtimeSessionKey = item.sessionKey
                matched.ownership = owned.ownership
                matched.record.isActive = item.status.hasActiveWork
                // Hermes stamps a session "last active: now" whenever it's resumed, with no new
                // message; only work in progress moves a saved chat up the list.
                if item.status.hasActiveWork {
                    matched.record.updatedAt = max(matched.record.updatedAt, item.lastActive)
                }
                if matched.catalog == nil && !owned.ownership.isReceipt {
                    matched.record.title = item.title.isEmpty ? "Untitled" : item.title
                    matched.record.catalogPreview = item.preview
                    matched.record.hasAcceptedMessage = matched.record.hasAcceptedMessage || item.messageCount > 0
                }
                if !item.model.isEmpty && (item.status.hasActiveWork || matched.record.sessionRuntime == nil || !owned.ownership.isReceipt) {
                    matched.record.sessionRuntime = .init(
                        model: item.model,
                        provider: matched.record.sessionRuntime?.provider,
                        observedAt: item.lastActive
                    )
                }
                profileBindings[index] = matched
                continue
            }

            // Idle, unmatched process objects are neither active work nor a
            // saved chat. Do not invent a durable catalog row for them.
            guard item.status.hasActiveWork else { continue }
            let appID = try DirectHermesSessionIdentity.appID(
                owner: owner,
                profileID: profile.id,
                anchorID: item.sessionKey
            )
            guard !profileBindings.contains(where: { $0.record.id == appID }) else {
                throw WorkspaceClientError.invalidResponse
            }
            var record = SessionRecord(
                id: appID,
                kind: .direct,
                agentIDs: [profile.id],
                title: item.title.isEmpty ? "Untitled" : item.title,
                remoteStoredID: item.sessionKey,
                openClawMain: usesOpenClaw ? profile.canonical?.id == item.sessionKey : nil,
                createdAt: item.startedAt,
                updatedAt: item.lastActive,
                hasAcceptedMessage: item.messageCount > 0
            )
            record.catalogPreview = item.preview
            record.isActive = true
            if !item.model.isEmpty {
                record.sessionRuntime = .init(model: item.model, provider: nil, observedAt: item.lastActive)
            }
            profileBindings.append(try Binding(
                coordinate: .init(
                    owner: owner,
                    profileID: profile.id,
                    sessionID: appID,
                    storedSessionID: item.sessionKey,
                    runtimeSessionID: item.runtimeID
                ),
                anchorID: item.sessionKey,
                record: record,
                durability: .draft,
                cwd: nil,
                canonicalRegistryID: nil,
                runtimeSessionKey: item.sessionKey,
                isLiveDiscoveryOnly: true,
                ownership: owned.ownership
            ))
        }
    }

    /// Resolve the session's persisted cwd through Hermes' project registry.
    /// `project: null` means the session is genuinely unassigned. A host that
    /// predates `projects.for_cwd` can still provide its session catalog, so
    /// only that explicit unsupported-operation result, or a nonmatching cwd
    /// fallback for a stale path, degrades to unassigned; malformed project
    /// payloads and transport responses still fail the authoritative load.
    private func projectAssociation(for cwd: String, profile: Profile,
                                    prefetch: DirectHermesCatalogPrefetch? = nil) async throws -> ProjectAssociation? {
        let path = try WorkspaceManagementDecoder.hostFolder(.string(cwd))
        do {
            let payload: [String: BighelpJSONValue] = ["profile": .string(profile.id), "cwd": .string(path)]
            let response: [String: BighelpJSONValue]
            if let prefetch {
                response = try await prefetch.value(.folder(projectAssociationKey(profile: profile, cwd: cwd)),
                                                    .projectsForCwd, payload)
                try requireOwner()
            } else {
                response = try await perform(.projectsForCwd, payload)
            }
            // Hermes resolves a deleted/nonexistent stored cwd to its current
            // completion cwd. That fallback is not evidence for a project
            // association: keep this row unassigned while allowing the rest
            // of the authoritative catalog to load.
            guard response["cwd"]?.string.map({ DirectHermesSessionValidation.sameFolder($0, path) }) == true else { return nil }
            switch response["project"] {
            case .null:
                return nil
            case .object(let row):
                let project = try WorkspaceManagementDecoder.project(row)
                guard !project.isArchived else { return nil }
                return ProjectAssociation(id: project.id, name: project.name)
            default:
                throw WorkspaceClientError.invalidResponse
            }
        } catch WorkspaceClientError.unavailable(.unsupportedOperation) {
            return nil
        }
    }

    private func listPagePayload(_ profile: Profile, offset: Int,
                                 options: DirectHermesSessionListOptions) -> [String: BighelpJSONValue] {
        var payload: [String: BighelpJSONValue] = [
            "profile": .string(profile.id), "limit": .integer(100), "offset": .integer(offset),
            "archived": .string(options.archived.rawValue), "order": .string(options.order.rawValue),
        ]
        if !options.sources.isEmpty { payload["sources"] = .string(options.sources.joined(separator: ",")) }
        if !options.excludedSources.isEmpty { payload["exclude_sources"] = .string(options.excludedSources.joined(separator: ",")) }
        if let path = options.cwdPrefix { payload["cwd_prefix"] = .string(path) }
        return payload
    }

    /// Asks for `profile`'s first page now and, once it says how many there are, the rest,
    /// with the folders of the chats each page lists. `list` reads them in order.
    private func prefetchPages(of profile: Profile, options: DirectHermesSessionListOptions,
                               into prefetch: DirectHermesCatalogPrefetch) {
        prefetch.start(.page(profile: profile.id, offset: 0), .sessionsList,
                       listPagePayload(profile, offset: 0, options: options)) { [weak self, weak prefetch] first in
            guard let self, let prefetch else { return }
            self.prefetchFolders(of: first, profile: profile, options: options, into: prefetch)
            // Without a total, the next page is known only from this one: `list` asks for each in turn.
            guard let rows = first["sessions"]?.array, first["offset"]?.integer == 0, first["limit"]?.integer == 100,
                  let total = first["total"]?.integer, total >= 0,
                  Self.pageHasMore(first, offset: 0, rows: rows.count) else { return }
            for offset in stride(from: 100, to: min(total, Self.listCapacity), by: 100) {
                prefetch.start(.page(profile: profile.id, offset: offset), .sessionsList,
                               self.listPagePayload(profile, offset: offset, options: options)) { [weak self, weak prefetch] page in
                    guard let self, let prefetch else { return }
                    self.prefetchFolders(of: page, profile: profile, options: options, into: prefetch)
                }
            }
        }
    }

    private func prefetchFolders(of page: [String: BighelpJSONValue], profile: Profile,
                                 options: DirectHermesSessionListOptions, into prefetch: DirectHermesCatalogPrefetch) {
        for row in page["sessions"]?.array ?? [] {
            guard let object = row.object else { continue }
            if options.archived == .include, !options.keepsDeliberatelyArchived,
               Self.isDeliberatelyArchived(object) { continue }
            guard let cwd = object["cwd"]?.string, !cwd.isEmpty,
                  let path = try? WorkspaceManagementDecoder.hostFolder(.string(cwd)) else { continue }
            prefetch.start(.folder(projectAssociationKey(profile: profile, cwd: cwd)), .projectsForCwd,
                           ["profile": .string(profile.id), "cwd": .string(path)])
        }
    }

    private func projectAssociationKey(profile: Profile, cwd: String) -> String {
        "\(profile.id.utf8.count):\(profile.id)\(cwd.utf8.count):\(cwd)"
    }

    private func preservingLiveBinding(_ incoming: Binding) -> Binding {
        let incoming = removingLiveBinding(incoming)
        guard let current = bindings[incoming.record.id],
              hasOwnership(current),
              DirectHermesSessionValidation.same(current.coordinate.profileID, incoming.coordinate.profileID),
              (current.coordinate.storedSessionID.flatMap { stored in
                  incoming.coordinate.storedSessionID.map {
                      DirectHermesSessionValidation.same(stored, $0)
                  }
              } == true || binding(incoming, containsStoredIdentity: current.anchorID)) else {
            return incoming
        }
        var merged = incoming
        guard let coordinate = try? WorkspaceSessionCoordinate(
            owner: incoming.coordinate.owner,
            profileID: incoming.coordinate.profileID,
            sessionID: incoming.coordinate.sessionID,
            storedSessionID: incoming.coordinate.storedSessionID,
            runtimeSessionID: current.coordinate.runtimeSessionID
        ) else { return incoming }
        merged.coordinate = coordinate
        merged.record.isActive = current.record.isActive
        if current.record.isActive { merged.record.updatedAt = max(merged.record.updatedAt, current.record.updatedAt) }
        if let runtime = current.record.sessionRuntime,
           runtime.observedAt > (merged.record.sessionRuntime?.observedAt ?? .distantPast) {
            merged.record.sessionRuntime = runtime
        }
        merged.runtimeSessionKey = current.runtimeSessionKey
        merged.ownership = current.ownership
        return merged
    }

    private func descriptor(_ binding: Binding) -> DirectHermesResolvedSession {
        .init(record: binding.record, coordinate: binding.coordinate, durability: binding.durability,
              canonicalRegistryID: binding.canonicalRegistryID, cwd: binding.cwd, catalog: binding.catalog)
    }

    private func detail(profileID: String, storedID: String) async throws -> [String: BighelpJSONValue] {
        let response = try await perform(.sessionDetail, [
            "session_id": .string(storedID), "profile": .string(profileID),
        ])
        guard let id = response["id"]?.string, DirectHermesSessionValidation.same(id, storedID),
              let profile = response["profile"]?.string,
              DirectHermesSessionValidation.same(profile, profileID) else {
            throw WorkspaceClientError.invalidResponse
        }
        return response
    }

    /// Whether `/api/sessions` has another page. Hermes 0.21.x sends no `has_more` and adds
    /// pinned sessions past the limit, so the row count can't tell; `total` can.
    private func refreshedCatalogCoordinate(for binding: Binding) async throws -> DirectHermesCatalogCoordinate {
        let profile = try await requireProfile(binding.coordinate.profileID)
        var offset = 0
        while offset <= DirectHermesSessionValidation.maximumSessions {
            let page = try await perform(.sessionsList, [
                "profile": .string(profile.id), "limit": .integer(100), "offset": .integer(offset),
                "archived": .string("include"), "order": .string("created"),
            ])
            guard let rows = page["sessions"]?.array,
                  rows.count <= DirectHermesSessionValidation.maximumSessions,
                  page["limit"]?.integer == 100, page["offset"]?.integer == offset else {
                throw WorkspaceClientError.invalidResponse
            }
            for row in rows {
                guard let object = row.object else { throw WorkspaceClientError.invalidResponse }
                let candidate = try catalogBinding(object, profile: profile)
                guard let catalog = candidate.catalog else { throw WorkspaceClientError.invalidResponse }
                let matches = DirectHermesSessionValidation.same(catalog.rowID, binding.anchorID)
                    || catalog.lineageRootID.map { DirectHermesSessionValidation.same($0, binding.anchorID) } == true
                    || catalog.lineageIDs?.contains(where: { DirectHermesSessionValidation.same($0, binding.anchorID) }) == true
                if matches { return catalog }
            }
            let hasMore = Self.pageHasMore(page, offset: offset, rows: rows.count)
            if rows.isEmpty || !hasMore { break }
            offset += page["limit"]?.integer ?? rows.count
        }
        throw WorkspaceClientError.conflict
    }

    /// The agent's Bot Chat when the listing doesn't have it: Hermes hides every Bot Chat, so the listing
    /// never does. The agent list names it (`canonical_session`); without this, each refresh dropped the
    /// chat from the app, and with it the open chat ("Route unavailable") once its runtime had ended.
    private func canonicalBotChat(_ profile: Profile, represented: Set<String>) -> Binding? {
        guard let canonical = profile.canonical,
              let appID = try? DirectHermesSessionIdentity.appID(owner: owner, profileID: profile.id,
                                                                anchorID: canonical.id),
              !represented.contains(appID) else { return nil }
        if let current = bindings[appID] {
            var updated = hasOwnership(current) ? current : removingLiveBinding(current)
            if let record = try? canonicalRecord(profile: profile, canonical: canonical, existing: updated.record) {
                updated.record = record
            }
            return updated
        }
        guard let record = try? canonicalRecord(profile: profile, canonical: canonical, existing: nil) else { return nil }
        return try? Binding(
            coordinate: WorkspaceSessionCoordinate(owner: owner, profileID: profile.id, sessionID: appID,
                                                   storedSessionID: canonical.resolvedID ?? canonical.id,
                                                   runtimeSessionID: nil),
            anchorID: canonical.id, record: record, durability: .persisted, cwd: nil,
            canonicalRegistryID: canonical.id)
    }

    private func canonicalRecord(profile: Profile, canonical: Registry, existing: SessionRecord?) throws -> SessionRecord {
        let appID = try DirectHermesSessionIdentity.appID(owner: owner, profileID: profile.id, anchorID: canonical.id)
        let storedID = canonical.resolvedID ?? canonical.id
        let hasRemoteMessage = (canonical.visibleMessageCount.map { $0 > 0 } ?? false) || !canonical.preview.isEmpty
        if var record = existing {
            record.remoteStoredID = storedID
            if usesOpenClaw {
                record.openClawMain = true
                record.title = "Main Chat"
            }
            if let source = canonical.source { record.remoteSource = source }
            if let updatedAt = canonical.effectiveUpdatedAt {
                record.updatedAt = record.isActive ? max(record.updatedAt, updatedAt) : updatedAt
            }
            if !canonical.preview.isEmpty {
                record.catalogPreview = canonical.preview
            } else if canonical.visibleMessageCount == 0 && !record.isActive
                        && !record.items.contains(where: { $0.role == .human }) {
                record.catalogPreview = ""
            }
            if let count = canonical.visibleMessageCount {
                record.hasAcceptedMessage = count > 0 || !canonical.preview.isEmpty
                    || record.items.contains(where: { $0.role == .human })
            } else if hasRemoteMessage {
                record.hasAcceptedMessage = true
            }
            return record
        }
        let started = canonical.startedAt ?? canonical.lastActive ?? .distantPast
        let updated = canonical.effectiveUpdatedAt ?? .distantPast
        var record = SessionRecord(
            id: appID, kind: .direct, agentIDs: [profile.id], title: usesOpenClaw ? "Main Chat" : "Bot Chat",
            remoteStoredID: storedID, remoteSource: canonical.source, openClawMain: usesOpenClaw ? true : nil,
            createdAt: started, updatedAt: updated,
            hasAcceptedMessage: hasRemoteMessage
        )
        record.catalogPreview = canonical.preview.isEmpty ? nil : canonical.preview
        return record
    }

    private func draftRecord(profile: Profile, storedID: String, title: String, source: String? = nil) throws -> SessionRecord {
        SessionRecord(id: try DirectHermesSessionIdentity.appID(owner: owner, profileID: profile.id, anchorID: storedID),
                      kind: .direct, agentIDs: [profile.id], title: title, remoteStoredID: storedID,
                      remoteSource: source, createdAt: now())
    }

    private func beginCreation(key: String, profileID: String) throws {
        try requireOwner()
        guard onCreationStateChange != nil else { throw DirectHermesSessionError.creationPersistenceRequired }
        guard bindings.count < DirectHermesSessionValidation.maximumSessions else { throw WorkspaceClientError.capacityExceeded }
        guard !creatingProfiles.contains(key) else { throw DirectHermesSessionError.creationInProgress(profileID: profileID) }
        guard creations[key] != nil || creations.count < 128 else { throw WorkspaceClientError.capacityExceeded }
        creatingProfiles.insert(key)
    }

    private func newCreation(profile: Profile, purpose: DirectHermesSessionCreationState.Purpose,
                             inProjectFolder: Bool = true,
                             folder: String? = nil,
                             intentID: UUID? = nil) async throws -> DirectHermesSessionCreationState {
        let cwd: String?
        if let folder { cwd = folder }
        else { cwd = inProjectFolder ? try await selectedFolderPath?(profile.id) : nil }
        try requireOwner()
        if let cwd { try DirectHermesSessionValidation.hostPath(cwd) }
        return .init(schemaVersion: 1, intentID: (intentID ?? UUID()).uuidString, scopeID: owner.cacheScopeID,
                     profileID: profile.id, purpose: purpose, connectionGeneration: owner.connectionGeneration,
                     phase: .createRequested, requestedCWD: cwd,
                     canonicalRegistryID: canonicalIDs[DirectHermesSessionIdentity.key(profile.id)]?.id)
    }

    private func dispatchCreate(_ state: inout DirectHermesSessionCreationState, profile: Profile,
                                title: String? = nil, startOn choice: SessionStartRuntime = .init()) async throws -> Binding {
        try persistBeforeDispatch(state)
        var payload: [String: BighelpJSONValue] = [
            "profile": .string(profile.id), "source": .string(DirectHermesReleaseContract.sessionSource),
            // One key per logical create (#440): a retry after a lost reply gets the same session back
            // while Hermes still has it, not a second one. Hermes without the key ignores it.
            "idempotency_key": .string(state.intentID.lowercased()),
        ]
        if let title { payload["title"] = .string(title) }
        // A per-session pick that beats the agent's defaults for this session only; Hermes
        // refuses a model that doesn't belong to the provider before anything exists.
        if let model = choice.model {
            payload["model"] = .string(try DirectHermesSessionValidation.text(model, maximum: 256, allowsEmpty: false))
            if let provider = choice.provider {
                payload["provider"] = .string(try DirectHermesSessionValidation.text(provider, maximum: 128, allowsEmpty: false))
            }
        }
        if let effort = choice.reasoningEffort {
            payload["reasoning_effort"] = .string(try DirectHermesSessionValidation.text(effort, maximum: 32, allowsEmpty: false))
        }
        if let fast = choice.fast { payload["fast"] = .boolean(fast) }
        if state.purpose == .firstCanonical {
            payload["title"] = .string("Bot Chat")
            payload["hidden"] = .boolean(true)
            payload["follow_profile_config"] = .boolean(true)
        }
        if let cwd = state.requestedCWD {
            payload["cwd"] = .string(cwd)
            // A deliberate pick. Otherwise Hermes puts an agent's own configured
            // folder first, and the chat would come back outside its project.
            payload["cwd_explicit"] = .boolean(true)
        }
        if let worktree = choice.worktree {
            var fields: [String: BighelpJSONValue] = ["name": .string(worktree.name)]
            fields["base"] = worktree.base.map(BighelpJSONValue.string)
            payload["openclaw_worktree"] = .object(fields)
        }
        // Keep the canonical fallback based on the original request. The
        // legacy compatibility probe below deliberately removes
        // `cwd_explicit`, but Hermes v1 consumes that flag when resolving the
        // requested project folder.
        let canonicalPayload = payload
        var requestedSource: String?
        let receipt: (response: [String: BighelpJSONValue], epoch: String?)
        do {
            receipt = try await performReceipt(.sessionCreate, payload)
        } catch WorkspaceClientError.rejected(code: "invalid_params", _) where payload["cwd_explicit"] != nil {
            // Released Hermes (0.21.5 and older) refuses fields it doesn't know. It
            // also doesn't put an agent's own folder first, so the plain request is
            // enough there.
            payload["cwd_explicit"] = nil
            do {
                receipt = try await performReceipt(.sessionCreate, payload)
            } catch WorkspaceClientError.rejected(code: "invalid_params", _) {
                requestedSource = DirectHermesReleaseContract.canonicalSessionCreationSource
                receipt = try await performReceipt(
                    .sessionCreate,
                    DirectHermesReleaseContract.canonicalSessionCreateParameters(canonicalPayload)
                )
            }
        } catch WorkspaceClientError.rejected(code: "invalid_params", _) {
            // Hermes 1.0's canonical gateway only accepts the `gui` source
            // and request_id for native creation. The first request keeps
            // compatibility with older hosts, then this one is safe to retry
            // because invalid_params means no session was admitted.
            requestedSource = DirectHermesReleaseContract.canonicalSessionCreationSource
            receipt = try await performReceipt(
                .sessionCreate,
                DirectHermesReleaseContract.canonicalSessionCreateParameters(canonicalPayload)
            )
        }
        let response = receipt.response
        guard response["message_count"]?.integer == 0, response["messages"]?.array?.isEmpty == true else {
            throw WorkspaceClientError.invalidResponse
        }
        let stored = try DirectHermesSessionValidation.string(response["stored_session_id"])
        let runtime = try DirectHermesSessionValidation.string(response["session_id"])
        guard let returnedProfile = response["info"]?.object?["profile_name"]?.string,
              DirectHermesSessionValidation.same(returnedProfile, profile.id) else {
            throw WorkspaceClientError.invalidResponse
        }
        if usesOpenClaw, response["info"]?.object?["openclaw_main"]?.boolean != false {
            throw WorkspaceClientError.invalidResponse
        }
        // A chosen model must be the one the session reports, or the work would run on another.
        if let model = choice.model, response["info"]?.object?["model"]?.string != model {
            throw DirectHermesSessionError.modelNotConfirmed(model)
        }
        state.storedSessionID = stored
        state.runtimeSessionID = runtime
        state.phase = .created
        try retain(state)
        let record = try draftRecord(profile: profile, storedID: stored,
                                     title: state.purpose == .firstCanonical ? "Bot Chat" : title ?? "New chat",
                                     source: requestedSource)
        let original = try Binding(
            coordinate: WorkspaceSessionCoordinate(owner: owner, profileID: profile.id, sessionID: record.id,
                                                   storedSessionID: stored, runtimeSessionID: runtime),
            anchorID: stored, record: record, durability: .draft, cwd: state.requestedCWD, canonicalRegistryID: nil
        )
        let binding = try attachedBinding(response, original: original, profile: profile, receiptEpoch: receipt.epoch)
        if let requested = state.requestedCWD {
            let isThere = binding.cwd.map { DirectHermesSessionValidation.sameFolder($0, requested) } == true
            // OpenClaw starts a chat in a worktree of the project when asked to, and always for a project
            // it cloned itself. It names the project's folder then.
            let isInItsWorktree = !isThere && binding.cwd != nil
                && response["info"]?.object?["openclaw_project_root"]?.string.map {
                    DirectHermesSessionValidation.sameFolder($0, requested)
                } == true
            guard choice.worktree == nil ? isThere || isInItsWorktree : isInItsWorktree else {
                throw DirectHermesSessionError.workspaceNotConfirmed
            }
        }
        return binding
    }

    private func persistBeforeDispatch(_ state: DirectHermesSessionCreationState) throws {
        try requireOwner()
        guard let sink = onCreationStateChange else { throw DirectHermesSessionError.creationPersistenceRequired }
        try sink(state)
        try requireOwner()
        creations[DirectHermesSessionIdentity.key(state.profileID)] = state
    }

    private func retain(_ state: DirectHermesSessionCreationState) throws {
        try requireOwner()
        creations[DirectHermesSessionIdentity.key(state.profileID)] = state
        guard let sink = onCreationStateChange else { throw DirectHermesSessionError.creationPersistenceRequired }
        try sink(state)
        try requireOwner()
    }
}
