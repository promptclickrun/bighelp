import Foundation

extension OpenClawAdministration {
    struct Runtime: Equatable {
        var model: String?
        var thinking: String?
        var speed: String
        var childModel: String?
        var childThinking: String?

        init(entry: Object?, defaults: Object?) {
            func primary(_ value: JSON?) -> String? {
                value?.string ?? value?.object?["primary"]?.string
            }
            model = primary(entry?["model"]) ?? primary(defaults?["model"])
            thinking = entry?["thinkingDefault"]?.string
            let fast = entry?["fastModeDefault"] ?? defaults?["fastModeDefault"]
            speed = fast?.string ?? (fast == .boolean(true) ? "fast" : "normal")
            let children = entry?["subagents"]?.object
            childModel = primary(children?["model"])
            childThinking = children?["thinking"]?.string
        }
    }

    /// The bot's chat and delegated-run defaults share a single revision.
    /// Patch only changed fields so provider failovers and model options survive.
    func changeRuntime(_ next: Runtime, from state: Settings) async throws {
        try begin(.configEdit)
        defer { end() }
        let old = state.runtime
        let modelChanged = old.model != next.model
        let childChanged = old.childModel != next.childModel
        let enablingFast = old.speed != next.speed && next.speed == "fast"
        if modelChanged || childChanged || enablingFast {
            let response = try await request("models.list", ["agentId": .string(state.agent),
                "includeDetails": .boolean(true), "view": .string("configured")])
            let catalog = try OpenClawWorkspace.rows(response["models"])
            func validate(_ reference: String?, fast: Bool) throws {
                let pair = OpenClawWorkspace.splitModel(reference)
                guard !pair.provider.isEmpty, !pair.id.isEmpty, let row = catalog.first(where: {
                    $0["provider"] == .string(pair.provider) && $0["id"] == .string(pair.id)
                }), row["manualSelectionAllowed"] != .boolean(false), row["available"] != .boolean(false),
                   !fast || row["supportsFastMode"] == .boolean(true) else {
                    throw WorkspaceClientError.unavailable(.unsupportedOperation)
                }
            }
            if modelChanged || enablingFast { try validate(next.model, fast: enablingFast) }
            if childChanged, next.childModel != nil { try validate(next.childModel, fast: false) }
        }
        func thinking(_ value: String?) throws -> JSON {
            guard let value else { return .null }
            guard Self.thinkingLevels.contains(value) else { throw WorkspaceClientError.invalidRequest }
            return .string(value)
        }
        var entry: Object = [:]
        if modelChanged, let primary = next.model { entry["model"] = .object(["primary": .string(primary)]) }
        if old.thinking != next.thinking { entry["thinkingDefault"] = try thinking(next.thinking) }
        if old.speed != next.speed {
            guard ["fast", "normal"].contains(next.speed) else { throw WorkspaceClientError.invalidRequest }
            entry["fastModeDefault"] = .boolean(next.speed == "fast")
        }
        var children: Object = [:]
        if childChanged {
            if let primary = next.childModel { children["model"] = .object(["primary": .string(primary)]) }
            else { children["model"] = state.childModelHasOptions ? .object(["primary": .null]) : .null }
        }
        if next.childThinking != old.childThinking { children["thinking"] = try thinking(next.childThinking) }
        if !children.isEmpty { entry["subagents"] = .object(children) }
        guard !entry.isEmpty else { return }
        let payload: Object = ["agents": .object(["entries": .object([state.agent: .object(entry)])])]
        let result = try await patch(payload, settings: state)
        guard result.runtime == next else { throw WorkspaceClientError.outcomeUnknown }
    }
}
