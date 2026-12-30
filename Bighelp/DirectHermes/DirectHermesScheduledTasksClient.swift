import Foundation

@MainActor
final class DirectHermesScheduledTasksClient: ScheduledTasksClient {
    private let scope: DirectHermesCoreRequestScope
    var openClawWorkspace: DirectHermesWorkspaceClient? {
        guard let workspace = scope.workspace as? DirectHermesWorkspaceClient, workspace.usesOpenClaw else { return nil }
        return workspace
    }
    private let servingProfileID: String?
    private let http: (any DirectHermesAuthenticatedHTTP)?
    private var blueprintCatalog: [String: ScheduledTaskBlueprint] = [:]

    init(
        workspace: any WorkspaceOperationPerforming,
        owner: WorkspaceOwner,
        currentOwner: @escaping @MainActor () -> WorkspaceOwner?,
        servingProfileID: String? = nil,
        http: (any DirectHermesAuthenticatedHTTP)? = nil
    ) {
        scope = .init(workspace: workspace, owner: owner, currentOwner: currentOwner)
        self.servingProfileID = servingProfileID
        self.http = http
    }

    func list(agentID: String?) async throws -> [ScheduledTask] {
        if let agentID { return try await listProfile(DirectHermesCoreRequestScope.profile(agentID)) }
        let catalog = try await scope.perform(.profilesList, ["include_sessions": .boolean(false)])
        let names = try WorkspaceManagementDecoder.rows(catalog["profiles"], maximum: 128).map {
            try DirectHermesCoreRequestScope.profile(WorkspaceManagementDecoder.text(
                WorkspaceManagementDecoder.object($0)["name"], maximum: 128
            ))
        }
        guard Set(names).count == names.count else { throw WorkspaceClientError.invalidResponse }
        var tasks: [ScheduledTask] = []
        // The native "all" endpoint suppresses individual profile failures. Separate reads
        // preserve an honest all-or-error catalog with this client's existing return type.
        for profile in names {
            tasks += try await listProfile(profile)
            guard tasks.count <= 500 else { throw WorkspaceClientError.capacityExceeded }
        }
        guard Set(tasks.map(\.identity)).count == tasks.count else { throw ScheduledTasksError.invalidCatalog }
        return tasks
    }

    func detail(id: String, agentID: String) async throws -> ScheduledTask {
        let profile = try DirectHermesCoreRequestScope.profile(agentID)
        let id = try DirectHermesCoreRequestScope.identifier(id)
        try scope.require(.schedulesRead, profile: profile)
        let response = try await request(.init(
            path: "/api/cron/jobs/\(Self.pathComponent(id))",
            method: .get,
            query: [.init(name: "profile", value: profile)],
            maximumResponseBytes: 524_288
        ))
        let row = try WorkspaceManagementDecoder.object(response)
        var task = try DirectHermesScheduledTaskCodec.task(response, profile: profile)
        guard task.id.utf8.elementsEqual(id.utf8) else { throw WorkspaceClientError.invalidResponse }
        // Optional extras: one this build can't read hides its own row, never the task's details.
        task.lastRun = try? DirectHermesScheduledTaskCodec.date(row["last_run_at"])
        task.lastError = try? WorkspaceManagementDecoder.optionalText(row["last_error"], maximum: 8_192)
        task.model = try? WorkspaceManagementDecoder.optionalText(row["model"], maximum: 512)
        task.provider = try? WorkspaceManagementDecoder.optionalText(row["provider"], maximum: 256)
        return task
    }

    func runs(id: String, agentID: String, limit: Int = 20) async throws -> [ScheduledTaskRun] {
        let profile = try DirectHermesCoreRequestScope.profile(agentID)
        let id = try DirectHermesCoreRequestScope.identifier(id)
        guard (1...100).contains(limit) else { throw WorkspaceClientError.invalidRequest }
        try scope.require(.schedulesRead, profile: profile)
        let response = try await request(.init(
            path: "/api/cron/jobs/\(Self.pathComponent(id))/runs",
            method: .get,
            query: [
                .init(name: "profile", value: profile),
                .init(name: "limit", value: String(limit)),
            ],
            maximumResponseBytes: 1_048_576
        ))
        return try Self.runs(response, profile: profile, requestedLimit: limit)
    }

    /// Reads one scheduled run's saved session metadata and full message transcript without
    /// triggering or resuming the session on the host.
    func runResult(sessionID: String, agentID: String) async throws -> ScheduledTaskRunResult {
        let profile = try DirectHermesCoreRequestScope.profile(agentID)
        let id = try DirectHermesCoreRequestScope.identifier(sessionID, maximum: 240)
        try scope.require(.sessionsRead, profile: profile)

        let detail: [String: BighelpJSONValue]
        do {
            detail = try await scope.perform(.sessionDetail, [
                "session_id": .string(id),
                "profile": .string(profile),
            ])
        } catch let error as WorkspaceClientError where Self.isNotFound(error) {
            throw ScheduledTaskRunLoadError.unavailable
        }
        guard let returnedID = detail["id"]?.string, DirectHermesSessionValidation.same(returnedID, id) else {
            throw WorkspaceClientError.invalidResponse
        }
        if let returnedProfile = detail["profile"] {
            guard let returnedProfile = returnedProfile.string,
                  DirectHermesSessionValidation.same(returnedProfile, profile) else {
                throw WorkspaceClientError.invalidResponse
            }
        }

        let pageLimit = 100
        var offset = 0
        var resolvedHistorySessionID: String?
        var allowedSessionIDs: Set<String> = [id]
        if let detailID = detail["id"]?.string, !detailID.isEmpty {
            allowedSessionIDs.insert(detailID)
        }
        if let parentSessionID = detail["parent_session_id"]?.string, !parentSessionID.isEmpty {
            allowedSessionIDs.insert(parentSessionID)
        }
        var allRows: [DirectHermesHistoryRow] = []
        var seenRowIDs = Set<Int>()
        var aggregateBytes = 0
        var reachedEnd = false
        let encoder = JSONEncoder()
        while offset < DirectHermesSessionValidation.maximumHistoryRows {
            let querySessionID = resolvedHistorySessionID ?? id
            let response: [String: BighelpJSONValue]
            do {
                response = try await scope.perform(.sessionHistory, [
                    "session_id": .string(querySessionID),
                    "profile": .string(profile),
                    "limit": .integer(pageLimit),
                    "offset": .integer(offset),
                    "order": .string("oldest"),
                    "include_compacted": .boolean(true),
                ])
            } catch let error as WorkspaceClientError where Self.isNotFound(error) {
                throw ScheduledTaskRunLoadError.unavailable
            }
            let stored = try DirectHermesSessionValidation.string(response["session_id"])
            if let expectedStored = resolvedHistorySessionID {
                guard DirectHermesSessionValidation.same(stored, expectedStored) else {
                    throw WorkspaceClientError.invalidResponse
                }
            } else {
                // Hermes may resolve a compacted session ID to its latest descendant on page 0.
                // Adopt the validated returned session ID for subsequent pages, and if compaction
                // occurred walk `parent_session_id` (bounded, profile-verified) to collect every
                // authenticated intermediate ancestor session ID for `include_compacted` rows.
                resolvedHistorySessionID = stored
                allowedSessionIDs.insert(stored)
                for key in ["lineage", "session_ids", "compacted_session_ids"] {
                    if let entries = response[key]?.array {
                        for entry in entries {
                            if let ancestor = try? DirectHermesSessionValidation.string(entry) {
                                allowedSessionIDs.insert(ancestor)
                            }
                        }
                    }
                }
                if !DirectHermesSessionValidation.same(stored, id) {
                    var cursor = stored
                    var visited: Set<String> = [cursor]
                    for _ in 0..<8 {
                        guard let hop = try? await scope.perform(.sessionDetail, [
                            "session_id": .string(cursor),
                            "profile": .string(profile),
                        ]) else { break }
                        if let hopProfile = hop["profile"]?.string,
                           !DirectHermesSessionValidation.same(hopProfile, profile) {
                            throw WorkspaceClientError.invalidResponse
                        }
                        if let hopID = try? DirectHermesSessionValidation.string(hop["id"]) {
                            allowedSessionIDs.insert(hopID)
                        }
                        guard let parent = try? DirectHermesSessionValidation.string(hop["parent_session_id"]),
                              visited.insert(parent).inserted else {
                            break
                        }
                        allowedSessionIDs.insert(parent)
                        if DirectHermesSessionValidation.same(parent, id) {
                            break
                        }
                        cursor = parent
                    }
                }
            }
            if let returnedProfile = response["profile"] {
                guard let returnedProfile = returnedProfile.string,
                      DirectHermesSessionValidation.same(returnedProfile, profile) else {
                    throw WorkspaceClientError.invalidResponse
                }
            }
            let values = response["messages"]?.array ?? response["data"]?.array
            guard let values, values.count <= pageLimit,
                  let pagination = response["pagination"]?.object,
                  pagination["offset"]?.integer == offset,
                  pagination["limit"]?.integer == pageLimit,
                  pagination["order"]?.string == "oldest",
                  pagination["returned"]?.integer == values.count else {
                throw WorkspaceClientError.invalidResponse
            }
            let pageRows = try values.map { try DirectHermesHistoryRow($0, allowedSessionIDs: allowedSessionIDs) }
            for row in pageRows {
                guard seenRowIDs.insert(row.id).inserted else {
                    throw WorkspaceClientError.invalidResponse
                }
                aggregateBytes += try encoder.encode(BighelpJSONValue.object(row.raw)).count
                guard aggregateBytes <= DirectHermesSessionValidation.maximumHistoryBytes else {
                    throw WorkspaceClientError.capacityExceeded
                }
                allRows.append(row)
                guard allRows.count <= DirectHermesSessionValidation.maximumHistoryRows else {
                    throw WorkspaceClientError.capacityExceeded
                }
            }
            let hasMore = pagination["has_more"]?.boolean
            if hasMore == false || (hasMore == nil && pageRows.count < pageLimit) {
                reachedEnd = true
                break
            }
            if pageRows.isEmpty {
                guard hasMore != true else { throw WorkspaceClientError.invalidResponse }
                reachedEnd = true
                break
            }
            offset += pageRows.count
        }
        guard reachedEnd else {
            throw WorkspaceClientError.capacityExceeded
        }
        return try ScheduledTaskRunResult.project(
            sessionID: id,
            agentID: profile,
            detail: detail,
            rows: allRows
        )
    }

    private static func isNotFound(_ error: WorkspaceClientError) -> Bool {
        if case .rejected(let code, _) = error {
            return code == "not_found"
        }
        return false
    }

    func blueprints() async throws -> [ScheduledTaskBlueprint] {
        let response = try await request(.init(
            path: "/api/cron/blueprints",
            method: .get,
            maximumResponseBytes: 1_048_576
        ))
        let blueprints = try Self.blueprints(response)
        blueprintCatalog = Dictionary(uniqueKeysWithValues: blueprints.map { ($0.key, $0) })
        return blueprints
    }

    func instantiate(
        _ blueprint: ScheduledTaskBlueprint,
        values: [String: String],
        agentID: String
    ) async throws -> ScheduledTask {
        let profile = try DirectHermesCoreRequestScope.profile(agentID)
        let key = try DirectHermesCoreRequestScope.identifier(blueprint.key, maximum: 160)
        guard blueprintCatalog[key] == blueprint,
              Set(blueprint.fields.map(\.name)).count == blueprint.fields.count else {
            throw ScheduledTasksError.invalidBlueprint
        }
        let values = try blueprint.validatedValues(values)
        let encodedValues = values.mapValues(BighelpJSONValue.string)
        guard try JSONEncoder().encode(encodedValues).count <= 65_536 else {
            throw WorkspaceClientError.capacityExceeded
        }
        try scope.require(.schedulesEdit, profile: profile)
        let receiptValue = try await request(.init(
            path: "/api/cron/blueprints/instantiate",
            method: .post,
            query: [.init(name: "profile", value: profile)],
            body: ["blueprint": .string(key), "values": .object(encodedValues)],
            maximumResponseBytes: 524_288
        ))
        let receipt = try DirectHermesScheduledTaskCodec.task(receiptValue, profile: profile)
        try scope.check()
        let readback = try await detail(id: receipt.id, agentID: profile)
        guard readback.identity == receipt.identity else { throw WorkspaceClientError.outcomeUnknown }
        return readback
    }

    func deliveryTargets() async throws -> [ScheduledTaskDeliveryTarget] {
        try DirectHermesScheduledTaskCodec.deliveryTargets(await scope.perform(.scheduledTaskDeliveryTargets, [:]))
    }

    func create(_ draft: ScheduledTaskDraft) async throws -> ScheduledTask {
        let profile = try DirectHermesCoreRequestScope.profile(draft.agentID)
        try scope.require(.schedulesEdit, profile: profile)
        var fields = try await fields(name: draft.name, instructions: draft.instructions,
            schedule: draft.schedule, delivery: draft.deliveryTarget, profile: profile)
        if openClawWorkspace != nil {
            fields["openclaw_schedule"] = draft.openClawSchedule.map(BighelpJSONValue.object)
            fields["allow_bot_tools"] = .boolean(draft.allowOpenClawTools)
            fields["timezone"] = .string(draft.schedule.timeZoneID)
            if let model = draft.openClawModel, !model.isEmpty { fields["model"] = .string(model) }
        }
        try scope.require(.schedulesEdit, profile: profile)
        let response = try await scope.perform(.scheduledTaskCreate, fields.merging(["profile": .string(profile)]) { _, new in new })
        return try confirmed(response, profile: profile, id: nil, fields: fields)
    }

    func update(id: String, agentID: String, changes: ScheduledTaskChanges) async throws -> ScheduledTask {
        let profile = try DirectHermesCoreRequestScope.profile(agentID)
        let id = try DirectHermesCoreRequestScope.identifier(id)
        try scope.require(.schedulesEdit, profile: profile)
        // Blank instructions are for a task whose script or skills are the job; Hermes refuses
        // an update that leaves a task with nothing to run.
        var fields = try await fields(name: changes.name, instructions: changes.instructions,
            schedule: changes.schedule, delivery: changes.deliveryTarget, profile: profile,
            allowsEmptyInstructions: true)
        if openClawWorkspace != nil {
            fields["openclaw_schedule"] = changes.openClawSchedule.map(BighelpJSONValue.object)
            if let zone = changes.schedule.requestedTimeZoneID { fields["timezone"] = .string(zone) }
            if let model = changes.openClawModel { fields["model"] = model.isEmpty ? .null : .string(model) }
        }
        try scope.require(.schedulesEdit, profile: profile)
        let response = try await scope.perform(.scheduledTaskUpdate, [
            "profile": .string(profile), "id": .string(id), "updates": .object(fields)
        ])
        return try confirmed(response, profile: profile, id: id, fields: fields)
    }

    func setPaused(_ paused: Bool, id: String, agentID: String) async throws -> ScheduledTask {
        let task = try await mutate(paused ? .scheduledTaskPause : .scheduledTaskResume, id: id, profile: agentID, capability: .schedulesEdit)
        guard task.status == (paused ? .paused : .active) else { throw WorkspaceClientError.outcomeUnknown }
        return task
    }

    func runNow(id: String, agentID: String) async throws -> ScheduledTask {
        // Hermes may atomically resume a paused task. Return its actual current/terminal
        // state; a run request does not synthesize a successful final result.
        try await mutate(.scheduledTaskRun, id: id, profile: agentID, capability: .schedulesRun)
    }

    func delete(id: String, agentID: String) async throws {
        if openClawWorkspace != nil {
            throw WorkspaceClientError.conflict
        }
        try await deleteReviewed(id: id, agentID: agentID, revision: nil)
    }

    func deleteOpenClaw(_ task: ScheduledTask) async throws {
        guard openClawWorkspace != nil, let revision = task.openClawRevision else { throw WorkspaceClientError.conflict }
        try await deleteReviewed(id: task.id, agentID: task.agentID, revision: revision)
    }

    private func deleteReviewed(id: String, agentID: String, revision: String?) async throws {
        let profile = try DirectHermesCoreRequestScope.profile(agentID)
        let id = try DirectHermesCoreRequestScope.identifier(id)
        try scope.require(.schedulesEdit, profile: profile)
        var params: [String: BighelpJSONValue] = ["profile": .string(profile), "id": .string(id)]
        params["expected_revision"] = revision.map(BighelpJSONValue.string)
        let result = try await scope.perform(.scheduledTaskDelete, params)
        guard result["ok"]?.boolean == true else { throw WorkspaceClientError.outcomeUnknown }
        let remaining = try await listProfile(profile)
        guard !remaining.contains(where: { $0.id.utf8.elementsEqual(id.utf8) }) else { throw WorkspaceClientError.outcomeUnknown }
    }

    private func listProfile(_ profile: String) async throws -> [ScheduledTask] {
        try DirectHermesScheduledTaskCodec.tasks(
            await scope.perform(.scheduledTasksList, ["profile": .string(profile)]), profile: profile
        )
    }

    private func fields(name: String, instructions: String, schedule: ScheduleInput, delivery: String,
                        profile: String, allowsEmptyInstructions: Bool = false) async throws -> [String: BighelpJSONValue] {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let instructions = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try WorkspaceManagementDecoder.text(.string(name), maximum: 240)
        _ = try WorkspaceManagementDecoder.text(.string(instructions), maximum: 256_000, empty: allowsEmptyInstructions)
        let request = try ScheduleRequestBuilder.hermesRequest(for: schedule)
        _ = try WorkspaceManagementDecoder.text(.string(request), maximum: 2_048)
        let targets = try await deliveryTargets()
        let target = try ScheduledTaskDeliverySelection.resolve(
            selectedID: delivery.contains(":") ? ScheduledTaskDeliverySelection.manualID : delivery,
            manualValue: delivery, targets: targets
        )
        if target != "local", !target.contains(":"), servingProfileID != profile {
            throw WorkspaceClientError.unavailable(.identityContextUnavailable)
        }
        return ["name": .string(name), "prompt": .string(instructions), "schedule": .string(request), "deliver": .string(target)]
    }

    func controlOpenClaw(_ task: ScheduledTask, run: Bool, pause: Bool = false) async throws -> ScheduledTask {
        guard openClawWorkspace != nil, let revision = task.openClawRevision else { throw WorkspaceClientError.conflict }
        let operation: WorkspaceOperation = run ? .scheduledTaskRun : (pause ? .scheduledTaskPause : .scheduledTaskResume)
        let result = try await mutate(operation, id: task.id, profile: task.agentID,
                                      capability: run ? .schedulesRun : .schedulesEdit, revision: revision)
        guard run || result.status == (pause ? .paused : .active) else { throw WorkspaceClientError.outcomeUnknown }
        return result
    }

    private func mutate(_ operation: WorkspaceOperation, id: String, profile: String,
                        capability: WorkspaceCapability, revision: String? = nil) async throws -> ScheduledTask {
        let profile = try DirectHermesCoreRequestScope.profile(profile)
        let id = try DirectHermesCoreRequestScope.identifier(id)
        try scope.require(capability, profile: profile)
        var params: [String: BighelpJSONValue] = ["profile": .string(profile), "id": .string(id)]
        params["expected_revision"] = revision.map(BighelpJSONValue.string)
        let result = try await scope.perform(operation, params)
        let task = try DirectHermesScheduledTaskCodec.task(.object(result), profile: profile)
        guard task.id.utf8.elementsEqual(id.utf8) else { throw WorkspaceClientError.outcomeUnknown }
        return task
    }

    private func confirmed(_ response: [String: BighelpJSONValue], profile: String, id: String?,
                           fields: [String: BighelpJSONValue]) throws -> ScheduledTask {
        let task = try DirectHermesScheduledTaskCodec.task(.object(response), profile: profile)
        if let id, !task.id.utf8.elementsEqual(id.utf8) { throw WorkspaceClientError.outcomeUnknown }
        if openClawWorkspace != nil {
            if let zone = fields["timezone"]?.string, response["schedule"]?.object?["kind"] == .string("cron"),
               response["openclaw_timezone"] != .string(zone) { throw WorkspaceClientError.outcomeUnknown }
            if let value = fields["model"] {
                let saved = [task.provider, task.model].compactMap { $0 }.joined(separator: "/")
                guard saved == (value.string ?? "") else { throw WorkspaceClientError.outcomeUnknown }
            }
        }
        let config = openClawWorkspace != nil ? fields["openclaw_schedule"]?.object : nil
        // OpenClaw checks saved code and destination before projecting safe display fields.
        let code = ["command", "script"].contains(config?["kind"]?.string ?? "")
        guard config == nil || task.openClawKind == config?["kind"]?.string,
              let name = fields["name"]?.string, task.name.utf8.elementsEqual(name.utf8),
              let prompt = fields["prompt"]?.string, code || task.instructions.utf8.elementsEqual(prompt.utf8)
                || (openClawWorkspace != nil && task.instructions.trimmingCharacters(in: .whitespacesAndNewlines) == prompt),
              let deliver = fields["deliver"]?.string, config != nil || task.deliveryTarget.utf8.elementsEqual(deliver.utf8),
              let request = fields["schedule"]?.string,
              DirectHermesScheduledTaskCodec.matches(task, request: request) else {
            throw WorkspaceClientError.outcomeUnknown
        }
        return task
    }

    private func request(_ request: DirectHermesHTTPRequest) async throws -> BighelpJSONValue {
        guard let http else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        try scope.check()
        if let body = request.body,
           try JSONEncoder().encode(BighelpJSONValue.object(body)).count > 524_288 {
            throw WorkspaceClientError.capacityExceeded
        }
        do {
            let response = try await http.request(request)
            try scope.check()
            guard try JSONEncoder().encode(response).count <= request.maximumResponseBytes else {
                throw WorkspaceClientError.capacityExceeded
            }
            return response
        } catch {
            do { try scope.check() } catch { throw error }
            throw Self.safeError(error)
        }
    }

    /// Hermes' run history, newest first: a chat for each agent run (`cron_<job>_<time>` before its
    /// unified runtime, `local-…` since) and a `cron_output:…` row for each script-only fire, which
    /// names no profile. A row that doesn't read is left out, never the whole history (#809).
    private static func runs(
        _ value: BighelpJSONValue,
        profile: String,
        requestedLimit: Int
    ) throws -> [ScheduledTaskRun] {
        typealias D = WorkspaceManagementDecoder
        let rows = try D.rows(D.object(value)["runs"], maximum: 100)
        var ids = Set<String>()
        return rows.prefix(requestedLimit).compactMap { value -> ScheduledTaskRun? in
            guard let row = value.object, let id = try? D.text(row["id"], maximum: 240),
                  (row["profile"]?.string).map({ $0.utf8.elementsEqual(profile.utf8) }) ?? true,
                  let started = try? DirectHermesScheduledTaskCodec.date(row["started_at"]),
                  ids.insert(id).inserted else { return nil }
            let ended = try? DirectHermesScheduledTaskCodec.date(row["ended_at"])
            return ScheduledTaskRun(
                id: id,
                agentID: profile,
                title: try? D.optionalText(row["title"], maximum: 240),
                preview: try? D.optionalText(row["preview"], maximum: 8_192),
                startedAt: started,
                lastActiveAt: (try? DirectHermesScheduledTaskCodec.date(row["last_active"])) ?? ended ?? started,
                endedAt: ended,
                isActive: row["is_active"]?.boolean ?? false,
                isArchived: row["archived"]?.boolean ?? false,
                model: try? D.optionalText(row["model"], maximum: 512),
                messageCount: max(0, row["message_count"]?.integer ?? 0),
                toolCallCount: max(0, row["tool_call_count"]?.integer ?? 0)
            )
        }
    }

    private static func blueprints(_ value: BighelpJSONValue) throws -> [ScheduledTaskBlueprint] {
        typealias D = WorkspaceManagementDecoder
        let payload = try D.object(value)
        let rows = try D.rows(payload["blueprints"], maximum: 128)
        var keys = Set<String>()
        return try rows.map { value in
            let row = try D.object(value)
            let key = try DirectHermesCoreRequestScope.identifier(D.text(row["key"], maximum: 160))
            guard keys.insert(key).inserted else { throw WorkspaceClientError.invalidResponse }
            let fieldRows = try D.rows(row["fields"], maximum: 64)
            var fieldNames = Set<String>()
            let fields = try fieldRows.map { fieldValue in
                let field = try D.object(fieldValue)
                let name = try DirectHermesCoreRequestScope.identifier(D.text(field["name"], maximum: 160))
                guard fieldNames.insert(name).inserted,
                      let rawKind = field["type"]?.string,
                      let kind = ScheduledTaskBlueprintFieldKind(rawValue: rawKind),
                      let isOptional = field["optional"]?.boolean,
                      let isStrict = field["strict"]?.boolean else {
                    throw WorkspaceClientError.invalidResponse
                }
                let optionRows = try D.rows(field["options"], maximum: 128)
                let options = try optionRows.map { try D.text($0, maximum: 1_024) }
                guard Set(options).count == options.count else { throw WorkspaceClientError.invalidResponse }
                return ScheduledTaskBlueprintField(
                    name: name,
                    kind: kind,
                    label: try D.text(field["label"], maximum: 240),
                    defaultValue: try D.optionalText(field["default"], maximum: 8_192),
                    options: options,
                    isOptional: isOptional,
                    isStrict: isStrict,
                    help: try D.text(field["help"], maximum: 2_048, empty: true)
                )
            }
            let tags = try D.rows(row["tags"], maximum: 64).map { try D.text($0, maximum: 160) }
            guard Set(tags).count == tags.count else { throw WorkspaceClientError.invalidResponse }
            return ScheduledTaskBlueprint(
                key: key,
                title: try D.text(row["title"], maximum: 240),
                summary: try D.text(row["description"], maximum: 4_096, empty: true),
                category: try D.text(row["category"], maximum: 160),
                tags: tags,
                fields: fields,
                scheduleDescription: try D.text(row["scheduleHuman"], maximum: 512)
            )
        }
    }

    private static func pathComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    private static func safeError(_ error: any Error) -> any Error {
        if error is CancellationError || error is WorkspaceClientError || error is ScheduledTasksError {
            return error
        }
        guard let direct = error as? DirectHermesError else { return WorkspaceClientError.transportUnavailable }
        if direct.outcomeIsUnknown { return WorkspaceClientError.outcomeUnknown }
        switch direct {
        case .invalidCredentials, .authenticationRequired, .cloudflareAccessDenied, .invalidAccessCredentials:
            return WorkspaceClientError.authenticationRequired
        case .rpcRejected(let code, _) where code == -32601: return WorkspaceClientError.unavailable(.unsupportedOperation)
        case .rpcRejected(_, let message): return WorkspaceClientError.rejected(code: nil, message: message)
        case .invalidResponse: return WorkspaceClientError.invalidResponse
        case .messageTooLarge, .tooManyRequests: return WorkspaceClientError.capacityExceeded
        default: return WorkspaceClientError.transportUnavailable
        }
    }
}
