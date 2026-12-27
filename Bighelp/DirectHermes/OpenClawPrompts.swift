import Foundation

/// One instance per Gateway socket. An OpenClaw question and an exec approval
/// may share an ID. Use a fresh local request ID for each presentation so that
/// a late tap cannot answer a replacement request, even after ID reuse.
@MainActor
final class OpenClawPrompts {
    typealias JSON = BighelpJSONValue
    private typealias Object = [String: JSON]
    private typealias Message = DirectHermesWire.Message

    private struct Pending {
        let remoteID: String
        let plugin: Bool
        let physicalID: String
        let expiresAtMs: Int
        let request: DirectHermesServerRequest
        let questions: [Question]

        var cancellation: Message {
            .event(.init(type: "request.cancel", sessionID: request.sessionID, payload: [
                "id": .string(request.id), "method": .string(request.method),
                "reason": .string("OpenClaw request ended"),
            ], sequence: nil))
        }
    }

    private var entries: [String: Pending] = [:]
    private var resolutionRevision: UInt64 = 0
    private var now: Int { Int(Date.now.timeIntervalSince1970 * 1_000) }

    /// Both snapshots are operator-wide. Only retain requests for the exact
    /// resumed session. A resolution received while the RPC was in flight
    /// invalidates that snapshot. Retry once and prefer live events on churn.
    func pending(_ sessionKey: String, sessionID: String, call: OpenClawWorkspace.Call) async {
        for (rpc, method) in [("exec.approval.list", "approval"), ("plugin.approval.list", "approval"),
                              ("question.list", "clarify")] {
            for _ in 0..<2 {
                let revision = resolutionRevision
                guard !Task.isCancelled, let result = try? await call(rpc, [:]), !Task.isCancelled else { break }
                guard revision == resolutionRevision else { continue }
                let rows = method == "approval" ? result.array : result.object?["questions"]?.array
                for row in rows ?? [] {
                    guard let payload = row.object, let id = Self.text(payload["id"], limit: 4_096) else { continue }
                    _ = admit(method, id: id, payload: payload, plugin: rpc == "plugin.approval.list") { key in
                        key.utf8.elementsEqual(sessionKey.utf8) ? sessionID : nil
                    }
                }
                break
            }
        }
    }

    func openRequests(_ sessionID: String) -> [JSON] {
        entries.values.compactMap { entry in
            let request = entry.request
            guard entry.expiresAtMs > now, request.sessionID?.utf8.elementsEqual(sessionID.utf8) == true else { return nil }
            return .object(["id": .string(request.id), "method": .string(request.method), "params": .object(request.params)])
        }
    }

    func receive(_ event: String, payload: [String: JSON],
                 presenting: (String) -> String? = { $0 }, sessionID: (String) -> String?) -> [DirectHermesWire.Message] {
        var messages: [Message] = []
        for (id, entry) in entries where entry.expiresAtMs <= now {
            entries.removeValue(forKey: id)
            messages.append(entry.cancellation)
        }
        let method: String
        switch event {
        case "exec.approval.requested", "exec.approval.resolved",
             "plugin.approval.requested", "plugin.approval.resolved": method = "approval"
        case "question.requested", "question.resolved": method = "clarify"
        default: return messages
        }
        guard let id = Self.text(payload["id"], limit: 4_096) else { return messages }
        let plugin = event.hasPrefix("plugin.")
        if event.hasSuffix(".resolved") {
            resolutionRevision &+= 1
            if let existing = existing(id: id, method: method), existing.plugin == plugin {
                entries.removeValue(forKey: existing.request.id)
                messages.append(existing.cancellation)
            }
            return messages
        }
        if let request = admit(method, id: id, payload: payload, plugin: plugin,
                               presenting: presenting, sessionID: sessionID) {
            messages.append(.request(request))
        }
        return messages
    }

    private func existing(id: String, method: String) -> Pending? {
        entries.values.first { $0.request.method == method && $0.remoteID.utf8.elementsEqual(id.utf8) }
    }

    private func admit(_ method: String, id: String, payload: Object, plugin: Bool,
                       presenting: (String) -> String? = { $0 }, sessionID: (String) -> String?) -> DirectHermesServerRequest? {
        let source = method == "approval" ? payload["request"]?.object : payload
        guard existing(id: id, method: method) == nil, entries.count < DirectHermesServerRequestState.maximumOpenRequests,
              let expires = payload["expiresAtMs"]?.integer, expires > now,
              let source, let key = Self.text(source["sessionKey"], limit: 4_096),
              let physical = sessionID(key), !physical.isEmpty,
              let runtime = presenting(physical), !runtime.isEmpty else { return nil }
        for reported in [source["sessionId"], payload["sessionId"]].compactMap({ $0 }) where reported != .null {
            guard reported == .string(physical) else { return nil }
        }
        if let agent = source["agentId"]?.string, !key.hasPrefix("agent:" + agent + ":") { return nil }

        var params: Object
        var questions: [Question] = []
        if method == "approval" {
            guard payload["approvalKind"] == .string(plugin ? "plugin" : "exec") || (!plugin && payload["approvalKind"] == nil),
                  payload["canDecide"] == nil || payload["canDecide"] == .boolean(true),
                  payload["hasReviewEvidence"] != .boolean(true),
                  source["hasReviewEvidence"] == nil || source["hasReviewEvidence"] == .boolean(false),
                  source["reviewEvidence"] == nil else { return nil }
            if plugin {
                guard let approval = Self.pluginApproval(source, id: id) else { return nil }
                params = approval
            } else {
                guard let approval = Self.approval(source, id: id) else { return nil }
                params = approval
            }
        } else {
            guard payload["status"] == .string("pending"), payload["answers"] == nil,
                  let rows = payload["questions"]?.array, (1...3).contains(rows.count) else { return nil }
            for row in rows {
                guard let fields = row.object, let question = Question(fields, message: payload["message"]?.string),
                      !questions.contains(where: { $0.id == question.id }) else { return nil }
                questions.append(question)
            }
            if questions.count == 1 {
                params = questions[0].params
            } else {
                params = ["questions": .array(questions.map { .object($0.params) })]
            }
            params["openclaw_question"] = .boolean(true)
        }
        if physical != runtime, method == "approval" {
            params["description"] = .string("Background task\n" + (params["description"]?.string ?? ""))
        }
        params["session_id"] = .string(runtime)
        let request = DirectHermesServerRequest(id: UUID().uuidString, method: method, params: params)
        entries[request.id] = Pending(remoteID: id, plugin: plugin, physicalID: physical, expiresAtMs: expires,
                                      request: request, questions: questions)
        return request
    }

    func resolve(_ request: DirectHermesServerRequest,
                 response: DirectHermesServerResponse) throws -> (method: String, params: [String: JSON], physicalID: String)? {
        guard let entry = entries[request.id], entry.request == request else { return nil }
        resolutionRevision &+= 1
        entries.removeValue(forKey: request.id)
        guard Double(entry.expiresAtMs) > Date.now.timeIntervalSince1970 * 1_000,
              case .result(let result) = response, let fields = result.object else { return nil }
        let id = JSON.string(entry.remoteID)
        if request.method == "approval" {
            guard fields.count == 2, fields["all"] == .boolean(false),
                  let choice = fields["choice"], request.params["choices"]?.array?.contains(choice) == true,
                  choice == .string("once") || choice == .string("deny") else {
                throw DirectHermesError.invalidResponse
            }
            let decision = choice == .string("once") ? "allow-once" : "deny"
            return (entry.plugin ? "plugin.approval.resolve" : "exec.approval.resolve",
                    ["id": id, "decision": .string(decision)], entry.physicalID)
        }
        if fields.isEmpty { return ("question.resolve", ["id": id, "cancel": .boolean(true)], entry.physicalID) }
        guard fields.count == 1 else { throw DirectHermesError.invalidResponse }
        var answers: Object = [:]
        if entry.questions.count == 1 {
            let question = entry.questions[0]
            answers[question.id] = try question.answers(fields["answer"])
        } else {
            guard let values = fields["answers"]?.object, values.count == entry.questions.count else {
                throw DirectHermesError.invalidResponse
            }
            for question in entry.questions { answers[question.id] = try question.answers(values[question.id]) }
        }
        return ("question.resolve", ["id": id, "answers": .object(["answers": .object(answers)])], entry.physicalID)
    }

    private static func text(_ value: JSON?, limit: Int) -> String? {
        guard let text = value?.string, !text.isEmpty, text.utf8.count <= limit, !text.contains("\0") else { return nil }
        return text
    }

    /// Only ordinary, explicitly offered decisions belong on a one-time
    /// confirmation sheet. Specialized evidence and grants stay in OpenClaw.
    private static func pluginApproval(_ row: Object, id: String) -> Object? {
        guard id.hasPrefix("plugin:"), row["scope"] == nil || row["scope"] == .null,
              let plugin = text(row["pluginId"], limit: 128),
              let title = text(row["title"], limit: 1_024),
              let description = text(row["description"], limit: 16_384),
              let offered = row["allowedDecisions"]?.array, offered.contains(.string("deny")) else { return nil }
        let choices = offered.contains(.string("allow-once")) ? ["once", "deny"] : ["deny"]
        var lines = ["OpenClaw plugin · " + plugin, description]
        for key in ["severity", "toolName", "detail"] {
            if let field = row[key], field != .null {
                guard let value = text(field, limit: 16_384) else { return nil }
                lines.append(value)
            }
        }
        return ["request_id": .string(id), "command": .string(title),
                "description": .string(lines.joined(separator: "\n")), "tool_name": .string("plugin"),
                "choices": .array(choices.map(JSON.string)), "allow_permanent": .boolean(false),
                "allow_session": .boolean(false)]
    }

    private static func approval(_ row: Object, id: String) -> Object? {
        // Use only the Gateway's display command. The raw argv, environment
        // values and systemRunPlan can contain sensitive material. Specialized
        // scopes and proposals require review in the OpenClaw client.
        guard let command = text(row["command"], limit: 65_536),
              row["scope"] == nil || row["scope"] == .null, row["streamProposal"] == nil else { return nil }
        var choices: [JSON] = []
        for (remote, local) in [("allow-once", "once"), ("deny", "deny")] {
            if let offered = row["allowedDecisions"], offered.array?.contains(.string(remote)) != true { continue }
            if let unavailable = row["unavailableDecisions"], unavailable.array?.contains(.string(remote)) != false { continue }
            choices.append(.string(local))
        }
        guard choices.contains(.string("deny")) else { return nil }
        var detail = ["OpenClaw exec"]
        for (field, label) in [("agentId", "Agent"), ("host", "Host"), ("nodeId", "Node"), ("cwd", "Directory")] {
            if let value = row[field]?.string { detail.append("\(label)  \(value)") }
        }
        if let keys = row["envKeys"]?.array {
            detail.append("Environment overrides  " + keys.compactMap(\.string).joined(separator: ", "))
        }
        if let warning = row["warningText"]?.string { detail.append(warning) }
        if let lines = row["commandAnalysis"]?.object?["warningLines"]?.array {
            detail.append(contentsOf: lines.compactMap(\.string))
        }
        let description = detail.joined(separator: "\n")
        guard description.utf8.count <= 65_536, !description.contains("\0") else { return nil }
        return ["request_id": .string(id), "command": .string(command), "description": .string(description),
                "tool_name": .string("exec"), "choices": .array(choices),
                "allow_permanent": .boolean(false), "allow_session": .boolean(false)]
    }

    private struct Question {
        let id: String
        let params: Object
        let multi: Bool
        let allowCustom: Bool
        private var options: [Data: String] = [:]

        @MainActor
        init?(_ row: Object, message: String?) {
            // The ordinary Clarify sheet cannot collect credentials, request a
            // desktop handoff or bind a resource. Never downgrade those inputs.
            guard row["isSecret"] == nil || row["isSecret"] == .boolean(false),
                  ["secretStore", "secretStoreExisting", "desktop", "url", "resource", "answerFormat"]
                    .allSatisfy({ row[$0] == nil }),
                  let id = text(row["questionId"], limit: 4_096),
                  let question = text(row["question"], limit: 65_536),
                  let rows = row["options"]?.array, rows.count <= 12 else { return nil }
            self.id = id
            multi = row["multiSelect"]?.boolean == true
            guard !multi || !rows.isEmpty else { return nil }
            allowCustom = rows.isEmpty || row["isOther"]?.boolean == true
            var lines = [question]
            if let message, message != question { lines.insert(message, at: 0) }
            var choices: [JSON] = []
            for choice in rows {
                guard let option = choice.object, option["preview"] == nil,
                      option["resourceUri"] == nil, option["thumbnail"] == nil,
                      let label = text(option["label"], limit: 10_000),
                      let value = text(option["value"] ?? option["label"], limit: 10_000),
                      options.updateValue(value, forKey: Data(label.utf8)) == nil else { return nil }
                choices.append(.string(label))
                if let detail = option["description"]?.string, !detail.isEmpty { lines.append("\(label) — \(detail)") }
            }
            let prompt = lines.joined(separator: "\n\n")
            guard prompt.utf8.count <= 65_536, !prompt.contains("\0") else { return nil }
            params = ["qid": .string(id), "question": .string(prompt),
                      "choices": .array(choices), "multi_select": .boolean(multi),
                      "allows_custom_response": .boolean(allowCustom)]
        }

        @MainActor
        func answers(_ input: JSON?) throws -> JSON {
            guard let raw = text(input, limit: 10_000) else { throw DirectHermesError.invalidResponse }
            let selected = multi ? (try? JSONDecoder().decode([String].self, from: Data(raw.utf8))) ?? [raw] : [raw]
            guard !selected.isEmpty, selected.count <= options.count + 1 else { throw DirectHermesError.invalidResponse }
            var custom = allowCustom
            var seen = Set<Data>()
            return .array(try selected.map { label in
                guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !label.contains("\0"),
                      seen.insert(Data(label.utf8)).inserted else { throw DirectHermesError.invalidResponse }
                if let value = options[Data(label.utf8)] { return .string(value) }
                guard custom else { throw DirectHermesError.invalidResponse }
                custom = false
                return .string(label)
            })
        }
    }
}
