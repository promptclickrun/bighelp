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
        let kind: String
        let originatingRun: String?
        let physicalID: String
        let expiresAtMs: Int
        let request: DirectHermesServerRequest
        let questions: [Question]
        var locked = false

        var cancellation: Message {
            .event(.init(type: "request.cancel", sessionID: request.sessionID, payload: [
                "id": .string(request.id), "method": .string(request.method),
                "reason": .string("OpenClaw request ended"),
            ], sequence: nil))
        }
    }

    private var entries: [String: Pending] = [:]
    private var resolutionRevision: UInt64 = 0
    private var reviews: [String: UUID] = [:]
    var secureTransport = false
    var gatewayBaseURL: URL?

    func isPending(id: String, sessionID: String, localID: String?) -> Bool {
        guard let localID, let entry = entries[localID] else { return false }
        return entry.request.method == "clarify" && entry.remoteID.utf8.elementsEqual(id.utf8)
            && entry.physicalID.utf8.elementsEqual(sessionID.utf8) && entry.expiresAtMs > now
    }

    func needsEvidence(_ row: [String: JSON]) -> Bool {
        row["hasReviewEvidence"] == .boolean(true) || row["request"]?.object?["hasReviewEvidence"] == .boolean(true)
    }

    /// Only accept evidence from the authenticated exact-ID read, never a
    /// broadcast or a cached list. A resolution or replacement cancels the read.
    func review(_ row: [String: JSON], call: OpenClawWorkspace.Call) async -> String? {
        guard let id = Self.text(row["id"], limit: 4096), let source = row["request"]?.object else { return nil }
        let token = UUID()
        reviews[id] = token
        defer { if reviews[id] == token { reviews[id] = nil } }
        guard let reply = try? await call("approval.get", ["id": .string(id), "includeReviewEvidence": .boolean(true),
                                                           "includeParticipation": .boolean(true)]).object,
              reviews[id] == token, let record = reply["approval"]?.object,
              record["id"] == .string(id), record["status"] == .string("pending"),
              record["expiresAtMs"] == row["expiresAtMs"], record["canDecide"] != .boolean(false),
              reply["canDecide"] != .boolean(false), let presentation = record["presentation"]?.object,
              presentation["kind"] == (row["approvalKind"] ?? .string("exec")),
              (record["sourceSessionKey"] ?? source["sessionKey"]) == source["sessionKey"],
              (presentation["pluginId"] ?? source["pluginId"]) == source["pluginId"],
              (presentation["title"] ?? source["title"]) == source["title"] else { return nil }
        return Self.text(reply["reviewEvidence"], limit: 1_048_576)
    }
    private var now: Int { Int(Date.now.timeIntervalSince1970 * 1_000) }

    /// All snapshots are operator-wide. Only retain requests for the exact
    /// resumed session. A resolution received while the RPC was in flight
    /// invalidates that snapshot. Retry once and prefer live events on churn.
    @discardableResult
    func pending(_ sessionKey: String, sessionID: String, presenting: (String) -> String? = { $0 },
                 systemRun: (String, String) -> Bool = { _, _ in false },
                 call: OpenClawWorkspace.Call) async -> [DirectHermesServerRequest] {
        var admitted: [DirectHermesServerRequest] = []
        for (rpc, method, kind) in [("exec.approval.list", "approval", "exec"),
                                   ("plugin.approval.list", "approval", "plugin"),
                                   ("openclaw.approval.list", "approval", "system-agent"),
                                   ("question.list", "clarify", "question")] {
            for _ in 0..<2 {
                let revision = resolutionRevision
                guard !Task.isCancelled, let result = try? await call(rpc, [:]), !Task.isCancelled else { break }
                guard revision == resolutionRevision else { continue }
                let rows = method == "approval" ? result.array : result.object?["questions"]?.array
                for row in rows ?? [] {
                    guard let payload = row.object, let id = Self.text(payload["id"], limit: 4_096) else { continue }
                    guard (method == "approval" ? payload["request"]?.object?["sessionKey"] : payload["sessionKey"]) == .string(sessionKey)
                    else { continue }
                    let evidence = needsEvidence(payload) ? await review(payload, call: call) : nil
                    guard revision == resolutionRevision else { break }
                    if let request = admit(method, id: id, payload: payload, kind: kind,
                                           evidence: evidence, presenting: presenting, systemRun: systemRun, sessionID: { key in
                        key.utf8.elementsEqual(sessionKey.utf8) ? sessionID : nil
                    }) { admitted.append(request) }
                }
                break
            }
        }
        return admitted
    }

    func openRequests(_ sessionID: String) -> [JSON] {
        entries.values.compactMap { entry in
            let request = entry.request
            guard entry.expiresAtMs > now, request.sessionID?.utf8.elementsEqual(sessionID.utf8) == true else { return nil }
            return .object(["id": .string(request.id), "method": .string(request.method), "params": .object(request.params)])
        }
    }

    /// The conversation these prompts belong to is gone.
    func end(physicalID: String) -> [DirectHermesWire.Message] {
        let ended = entries.filter { $0.value.physicalID == physicalID }
        for id in ended.keys { entries.removeValue(forKey: id) }
        return ended.values.map(\.cancellation)
    }

    func receive(_ event: String, payload: [String: JSON], evidence: String? = nil,
                 presenting: (String) -> String? = { $0 },
                 systemRun: (String, String) -> Bool = { _, _ in false }, sessionID: (String) -> String?) -> [DirectHermesWire.Message] {
        var messages: [Message] = []
        for (id, entry) in entries where entry.expiresAtMs <= now {
            entries.removeValue(forKey: id)
            messages.append(entry.cancellation)
        }
        let method: String
        switch event {
        case "exec.approval.requested", "exec.approval.resolved",
             "plugin.approval.requested", "plugin.approval.resolved",
             "openclaw.approval.requested", "openclaw.approval.resolved": method = "approval"
        case "question.requested", "question.resolved": method = "clarify"
        default: return messages
        }
        guard let id = Self.text(payload["id"], limit: 4_096) else { return messages }
        let kind = event.hasPrefix("openclaw.") ? "system-agent" : event.hasPrefix("plugin.") ? "plugin" : method == "approval" ? "exec" : "question"
        if event.hasSuffix(".resolved") {
            if method == "approval" { reviews[id] = nil }
            resolutionRevision &+= 1
            if let existing = existing(id: id, method: method), existing.kind == kind {
                entries.removeValue(forKey: existing.request.id)
                messages.append(existing.cancellation)
            }
            return messages
        }
        if let request = admit(method, id: id, payload: payload, kind: kind, evidence: evidence,
                               presenting: presenting, systemRun: systemRun, sessionID: sessionID) {
            messages.append(.request(request))
        }
        return messages
    }

    private func existing(id: String, method: String) -> Pending? {
        entries.values.first { $0.request.method == method && $0.remoteID.utf8.elementsEqual(id.utf8) }
    }

    private func admit(_ method: String, id: String, payload: Object, kind: String, evidence: String?,
                       presenting: (String) -> String? = { $0 },
                       systemRun: (String, String) -> Bool, sessionID: (String) -> String?) -> DirectHermesServerRequest? {
        let source = method == "approval" ? payload["request"]?.object : payload
        guard existing(id: id, method: method) == nil, entries.count < DirectHermesServerRequestState.maximumOpenRequests,
              let expires = payload["expiresAtMs"]?.integer, expires > now,
              let source, let key = Self.text(source["sessionKey"], limit: 4_096),
              let physical = sessionID(key), !physical.isEmpty,
              let runtime = presenting(physical), !runtime.isEmpty else { return nil }
        var originatingRun: String?
        if kind == "system-agent" {
            // The system agent's sessionId is its private delegation conversation, NOT the chat
            // requesting the change. Its explicit originating key and run ID must identify a
            // currently active run of this exact physical chat, checked against Gateway inventory.
            guard let run = Self.text(source["runId"], limit: 512),
                  let delegation = Self.text(source["sessionId"], limit: 512), delegation != physical,
                  let agent = source["agentId"]?.string, key.hasPrefix("agent:" + agent + ":"),
                  systemRun(physical, run), payload["sessionId"] == nil || payload["sessionId"] == .string(delegation)
            else { return nil }
            originatingRun = run
        } else {
            for reported in [source["sessionId"], payload["sessionId"]].compactMap({ $0 }) where reported != .null {
                guard reported == .string(physical) else { return nil }
            }
        }
        if let agent = source["agentId"]?.string, !key.hasPrefix("agent:" + agent + ":") { return nil }

        let localID = UUID().uuidString
        var params: Object
        var questions: [Question] = []
        var locked = false
        if method == "approval" {
            guard payload["approvalKind"] == .string(kind) || (kind != "plugin" && payload["approvalKind"] == nil),
                  payload["canDecide"] == nil || payload["canDecide"] == .boolean(true),
                  !needsEvidence(payload) || evidence != nil,
                  source["reviewEvidence"] == nil else { return nil }
            if kind == "system-agent" {
                guard let approval = Self.systemApproval(source, id: id) else { return nil }
                params = approval
            } else if kind == "plugin" {
                guard let approval = Self.pluginApproval(source, id: id) else { return nil }
                params = approval
            } else {
                guard let approval = Self.approval(source, id: id) else { return nil }
                params = approval
            }
            var detail = params["description"]?.string ?? ""
            for field in ["scope", "streamProposal", "externalResolution"] {
                guard let value = source[field], value != .null else { continue }
                guard let object = value.object else { return nil }
                if field == "scope" {
                    guard let kind = object["kind"]?.string,
                          ["message-send", "payment", "standing-grant", "external-post", "participant-session-grant"].contains(kind)
                    else { return nil }
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                guard let encoded = try? encoder.encode(value) else { return nil }
                detail += "\n\n" + field + "\n" + String(decoding: encoded, as: UTF8.self)
            }
            if let evidence { detail += "\n\nReview evidence\n" + evidence }
            if params["allow_permanent"] == .boolean(true) {
                detail += "\n\nAlways Approve grants future matching requests without asking again."
            }
            guard detail.utf8.count <= 1_200_000 else { return nil }
            params["description"] = .string(detail)
            params["openclaw_approval"] = .boolean(true)
        } else {
            guard payload["status"] == .string("pending"), payload["answers"] == nil,
                  let rows = payload["questions"]?.array, (1...10).contains(rows.count) else { return nil }
            for row in rows {
                guard let fields = row.object, let question = Question(fields, message: payload["message"]?.string,
                    secure: secureTransport, baseURL: gatewayBaseURL, requestID: id, sessionID: physical, sessionKey: key, localID: localID),
                      !questions.contains(where: { $0.id == question.id }) else { return nil }
                questions.append(question)
            }
            if questions.contains(where: \.locked) {
                // A secret never travels over unencrypted HTTP. Dropping the request left the bot
                // waiting it out (15 minutes) with nothing on screen, so show a card that can only
                // skip: no field, and a skip is all it ever sends.
                let asked = questions.compactMap { $0.params["question"]?.string } + [
                    "This connection uses unencrypted HTTP, so Bighelp won't send a secret over it. "
                        + "Answer in OpenClaw on the computer, or connect over HTTPS. "
                        + "Skip tells the bot that no answer came."]
                let text = asked.joined(separator: "\n\n")
                guard text.utf8.count <= 65_536 else { return nil }
                params = ["question": .string(text), "choices": .array([.string("Skip")]),
                          "multi_select": .boolean(false), "allows_custom_response": .boolean(false)]
                locked = true
            } else if questions.count == 1 {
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
        let request = DirectHermesServerRequest(id: localID, method: method, params: params)
        entries[request.id] = Pending(remoteID: id, kind: kind, originatingRun: originatingRun, physicalID: physical, expiresAtMs: expires,
                                      request: request, questions: questions, locked: locked)
        if method == "approval" {
            asked.append(id)
            if asked.count > 64 { asked.removeFirst() }
        }
        return request
    }

    /// Approvals this device had a card for, newest last. The Gateway can say that a run waits after the
    /// person answered, when the card is gone and so is the request from the Gateway's list.
    private var asked: [String] = []

    func offers(approval id: String) -> Bool {
        existing(id: id, method: "approval") != nil || asked.contains(id)
    }

    func origin(of request: DirectHermesServerRequest) -> String? {
        guard let entry = entries[request.id], entry.request == request else { return nil }
        return entry.physicalID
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
                  choice == .string("once") || choice == .string("deny") || choice == .string("always") else {
                throw DirectHermesError.invalidResponse
            }
            let decision = choice == .string("once") ? "allow-once" : choice == .string("always") ? "allow-always" : "deny"
            if entry.kind == "system-agent" {
                return ("approval.resolve", ["id": id, "kind": .string("system-agent"),
                                             "decision": .string(decision)], entry.physicalID)
            }
            return (entry.kind == "plugin" ? "plugin.approval.resolve" : "exec.approval.resolve",
                    ["id": id, "decision": .string(decision)], entry.physicalID)
        }
        if fields.isEmpty || entry.locked {
            return ("question.resolve", ["id": id, "cancel": .boolean(true)], entry.physicalID)
        }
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
        var resolution: Object = ["id": id, "answers": .object(["answers": .object(answers)])]
        let restrictions = entry.questions.compactMap(\.allowedHosts)
        if let first = restrictions.first {
            guard restrictions.allSatisfy({ $0 == first }) else { throw DirectHermesError.invalidResponse }
            resolution["secretStoreAllowedHosts"] = first
        }
        return ("question.resolve", resolution, entry.physicalID)
    }

    private static func text(_ value: JSON?, limit: Int) -> String? {
        guard let text = value?.string, !text.isEmpty, text.utf8.count <= limit, !text.contains("\0") else { return nil }
        return text
    }

    func systemRun(for request: DirectHermesServerRequest) -> String? {
        guard let entry = entries[request.id], entry.request == request else { return nil }
        return entry.originatingRun
    }

    func end(systemRun: String, physicalID: String) -> [DirectHermesWire.Message] {
        let ended = entries.filter { $0.value.physicalID == physicalID && $0.value.originatingRun == systemRun }
        for id in ended.keys { entries.removeValue(forKey: id) }
        if !ended.isEmpty { resolutionRevision &+= 1 }
        return ended.values.map(\.cancellation)
    }

    /// A refreshed native session can tell us it finished while no terminal frame reached
    /// this socket. Withdraw the stale delegated cards before replaying any pending requests.
    func reconcileSystemRuns(physicalID: String, active: Set<String>) -> [DirectHermesWire.Message] {
        let ended = entries.filter { entry in
            entry.value.physicalID == physicalID && entry.value.originatingRun.map { !active.contains($0) } == true
        }
        for id in ended.keys { entries.removeValue(forKey: id) }
        if !ended.isEmpty { resolutionRevision &+= 1 }
        return ended.values.map(\.cancellation)
    }

    private static func systemApproval(_ row: Object, id: String) -> Object? {
        guard id.hasPrefix("system-agent:"),
              let title = text(row["title"], limit: 1_024),
              let description = text(row["description"], limit: 65_536),
              row["command"] == .string(description),
              let hash = text(row["proposalHash"], limit: 64),
              hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let offered = row["allowedDecisions"]?.array, offered.contains(.string("deny")),
              offered.allSatisfy({ $0 == .string("deny") || $0 == .string("allow-once") }) else { return nil }
        let choices = [ ("allow-once", "once"), ("deny", "deny") ].compactMap { remote, local -> JSON? in
            offered.contains(.string(remote)) && row["unavailableDecisions"]?.array?.contains(.string(remote)) != true
                ? .string(local) : nil
        }
        guard choices.contains(.string("deny")) else { return nil }
        return ["request_id": .string(id), "command": .string(description), "description": .string(title),
                "tool_name": .string("openclaw_setup"), "choices": .array(choices),
                "allow_permanent": .boolean(false), "allow_session": .boolean(false)]
    }

    /// Long-lived grants must be explicitly offered by the authority.
    private static func pluginApproval(_ row: Object, id: String) -> Object? {
        guard id.hasPrefix("plugin:"),
              let plugin = text(row["pluginId"], limit: 128),
              let title = text(row["title"], limit: 1_024),
              let description = text(row["description"], limit: 16_384),
              let offered = row["allowedDecisions"]?.array, offered.contains(.string("deny")) else { return nil }
        var choices: [String] = []
        for (remote, local) in [("allow-once", "once"), ("allow-always", "always"), ("deny", "deny")] {
            if offered.contains(.string(remote)), row["unavailableDecisions"]?.array?.contains(.string(remote)) != true {
                choices.append(local)
            }
        }
        guard choices.contains("deny") else { return nil }
        var lines = ["OpenClaw plugin · " + plugin, description]
        for key in ["severity", "toolName", "detail"] {
            if let field = row[key], field != .null {
                guard let value = text(field, limit: 16_384) else { return nil }
                lines.append(value)
            }
        }
        return ["request_id": .string(id), "command": .string(title),
                "description": .string(lines.joined(separator: "\n")), "tool_name": .string("plugin"),
                "choices": .array(choices.map(JSON.string)), "allow_permanent": .boolean(choices.contains("always")),
                "allow_session": .boolean(false)]
    }

    private static func approval(_ row: Object, id: String) -> Object? {
        // Use only the Gateway's display command. The raw argv, environment
        // values and systemRunPlan can contain sensitive material.
        guard let command = text(row["command"] ?? row["commandText"], limit: 65_536) else { return nil }
        var choices: [JSON] = []
        for (remote, local) in [("allow-once", "once"), ("allow-always", "always"), ("deny", "deny")] {
            if local == "always" && row["allowedDecisions"] == nil { continue }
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
                "allow_permanent": .boolean(choices.contains(.string("always"))), "allow_session": .boolean(false)]
    }

    private struct Question {
        let id: String
        let params: Object
        let multi: Bool
        let allowCustom: Bool
        let linesFormat: Bool
        let resourceInput: Bool
        let allowedHosts: JSON?
        let allowEmpty: Bool
        let secret: Bool
        /// A secret this connection may not carry.
        let locked: Bool
        private var options: [Data: String] = [:]

        @MainActor
        init?(_ row: Object, message: String?, secure: Bool, baseURL: URL?, requestID: String,
              sessionID: String, sessionKey: String, localID: String) {
            guard let id = text(row["questionId"], limit: 4_096),
                  let question = text(row["question"], limit: 65_536),
                  let rows = row["options"]?.array, rows.count <= 64,
                  row["isSecret"] == nil || row["isSecret"]?.boolean != nil,
                  row["answerFormat"] == nil || row["answerFormat"] == .string("lines") else { return nil }
            secret = row["isSecret"] == .boolean(true) || row["secretStore"] != nil
            guard !secret || (rows.isEmpty && row["desktop"] == nil && row["resource"] == nil),
                  row["secretStoreExisting"] == nil || row["secretStore"]?.object != nil else { return nil }
            locked = secret && !secure
            if let binding = row["secretStore"] {
                guard let store = binding.object, let name = text(store["name"], limit: 128),
                      name.range(of: "^[A-Z][A-Z0-9_]*$", options: .regularExpression) != nil,
                      store["kind"] == .string("env") || store["kind"] == .string("secret") else { return nil }
                if let hosts = store["allowedHosts"] {
                    guard let list = hosts.array, list.count <= 128,
                          list.allSatisfy({ text($0, limit: 253) != nil }) else { return nil }
                }
            }
            allowedHosts = row["secretStore"]?.object?["allowedHosts"]
            if let desktop = row["desktop"] {
                guard let source = desktop.object?["source"]?.object, let kind = source["kind"]?.string,
                      kind == "host" || (kind == "environment" && source["environmentId"]?.string != nil)
                          || (kind == "node" && source["nodeId"]?.string != nil) else { return nil }
            }
            if let resource = row["resource"] {
                guard let selection = resource.object?["selection"]?.string, ["implicit", "explicit"].contains(selection)
                else { return nil }
            }
            if let url = row["url"] {
                guard let value = text(url, limit: 2048), let link = URL(string: value), link.scheme == "https",
                      link.host != nil, link.user == nil, link.password == nil else { return nil }
            }
            allowEmpty = row["allowEmpty"] == .boolean(true) && !secret
            linesFormat = row["answerFormat"] == .string("lines") && !secret
            self.id = id
            resourceInput = row["resource"]?.object?["userOptions"] != nil
            multi = row["multiSelect"]?.boolean == true && (!rows.isEmpty || resourceInput)
            allowCustom = rows.isEmpty || row["isOther"]?.boolean == true || row["resource"]?.object?["userOptions"] != nil
            var lines = [question]
            if let store = row["secretStore"]?.object, let name = store["name"]?.string {
                lines.append((row["secretStoreExisting"] == nil ? "Save " : "Replace ") + name + " on this Gateway.")
                if let reason = store["reason"]?.string { lines.append(reason) }
                if let hosts = allowedHosts?.array {
                    lines.append("Allowed hosts  " + hosts.compactMap(\.string).joined(separator: ", "))
                }
            } else if secret, !locked { lines.append("This value will be sent to OpenClaw.") }
            if let message, message != question { lines.insert(message, at: 0) }
            var choices: [JSON] = []
            for choice in rows {
                guard let option = choice.object,
                      let label = text(option["label"], limit: 10_000),
                      let value = text(option["value"] ?? option["resourceUri"] ?? option["label"], limit: 10_000),
                      options.updateValue(value, forKey: Data(label.utf8)) == nil else { return nil }
                choices.append(.string(label))
                if let uri = option["resourceUri"]?.string { lines.append(label + "  " + uri) }
                if let title = option["preview"]?.object?["title"]?.string { lines.append(title) }
                if let detail = option["description"]?.string, !detail.isEmpty { lines.append("\(label) — \(detail)") }
            }
            let prompt = lines.joined(separator: "\n\n")
            guard prompt.utf8.count <= 65_536, !prompt.contains("\0") else { return nil }
            var input = row.filter { ["resource", "desktop", "url", "multiSelect", "questionId", "answerFormat"].contains($0.key) }
            if !secret {
                input["defaultAnswers"] = row["defaultAnswers"]
                input["options"] = .array(rows)
            }
            input["isSecret"] = .boolean(secret)
            input["allowEmpty"] = .boolean(allowEmpty)
            input["requestId"] = .string(requestID)
            input["localId"] = .string(localID)
            input["sessionId"] = .string(sessionID)
            input["sessionKey"] = .string(sessionKey)
            input["gatewayBaseURL"] = baseURL.map { .string($0.absoluteString) }
            params = ["gateway_input": .object(input), "qid": .string(id), "question": .string(prompt),
                      "choices": .array(choices), "multi_select": .boolean(multi),
                      "allows_custom_response": .boolean(allowCustom)]
        }

        @MainActor
        func answers(_ input: JSON?) throws -> JSON {
            if input == .string(""), allowEmpty { return .array([]) }
            guard let raw = text(input, limit: 10_000) else { throw DirectHermesError.invalidResponse }
            if secret { return .array([.string(raw)]) }
            if linesFormat && options.isEmpty {
                return .array(raw.components(separatedBy: .newlines).filter { !$0.isEmpty }.map(JSON.string))
            }
            let selected = multi ? (try? JSONDecoder().decode([String].self, from: Data(raw.utf8))) ?? [raw] : [raw]
            guard !selected.isEmpty, selected.count <= (resourceInput ? 64 : options.count + 1) else { throw DirectHermesError.invalidResponse }
            var custom = allowCustom
            var seen = Set<Data>()
            return .array(try selected.map { label in
                guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !label.contains("\0"),
                      seen.insert(Data(label.utf8)).inserted else { throw DirectHermesError.invalidResponse }
                if let value = options[Data(label.utf8)] { return .string(value) }
                guard custom else { throw DirectHermesError.invalidResponse }
                custom = resourceInput
                return .string(label)
            })
        }
    }
}

extension OpenClawGateway {
    /// The four lists are operator-wide. Read only what this pairing may read.
    var promptLists: OpenClawWorkspace.Call {
        { [self] name, input in
            guard methods.contains(name), (name != "openclaw.approval.list" || methods.contains("approval.resolve")),
                  scopes.contains("operator.admin") ||
                    scopes.contains(name == "question.list" ? "operator.questions" : "operator.approvals") else {
                throw DirectHermesError.unsupportedAuthentication
            }
            return try await call(name, input)
        }
    }

    /// The Gateway asks for a yes only on the device that sent the message and on devices paired
    /// to manage it, but it tells every device that the run waits. On a device that was not asked
    /// the chat only looked busy, for up to half an hour. Say why on the command's own row.
    /// It says that the wait is over too, and then nothing until the command is done: the line goes then.
    func noteApprovalElsewhere(_ payload: Object) {
        guard payload["stream"]?.string == "lifecycle", let data = payload["data"]?.object,
              let phase = data["phase"]?.string, ["waiting-approval", "approval-resolved"].contains(phase),
              let approval = data["approvalId"]?.string,
              let tool = data["toolCallId"]?.string, let key = payload["sessionKey"]?.string,
              let run = payload["runId"]?.string, let id = keyIndex[key], let session = sessions[id],
              session.attached else { return }
        guard phase == "waiting-approval" else {
            session.answeredApprovals.insert(approval)
            guard var row = session.waitingElsewhere.removeValue(forKey: tool) else { return }
            // Without the field the row would keep the words it has.
            row["context"] = .string("")
            publish?([session.event("tool.progress", row)])
            return
        }
        guard !prompts.offers(approval: approval) else { return }
        let list = approval.hasPrefix("plugin:") ? "plugin.approval.list" : "exec.approval.list"
        Task { @MainActor [weak self] in
            // The request can come after this event. The list holds what this device may answer.
            // A run that ended meanwhile gets no line: nothing would ever finish that row.
            guard let self, let rows = try? await self.promptLists(list, [:]).array,
                  !rows.contains(where: { $0.object?["id"]?.string == approval }),
                  !self.prompts.offers(approval: approval), self.sessions[id] === session, session.attached,
                  session.runs.contains(run), !session.answeredApprovals.contains(approval) else { return }
            var row: Object = ["tool_id": .string(tool),
                               "context": .string("Waiting for approval on the device that sent this message")]
            if let command = data["command"] {
                let call = OpenClawTool("exec", .object(["command": command]))
                row["name"] = .string(call.name)
                row["args"] = call.arguments
            }
            session.waitingElsewhere[tool] = row
            self.publish?([session.event("tool.progress", row)])
        }
    }

    /// Gives the Gateway the person's answer. False when only a new socket can tell
    /// whether the Gateway took it.
    func answer(_ request: DirectHermesServerRequest, response: DirectHermesServerResponse) async -> Bool {
        guard let physical = prompts.origin(of: request), let parent = promptParent(physical),
              parent.id == request.sessionID, let origin = sessions[physical] else {
            _ = try? prompts.resolve(request, response: response)
            return true
        }
        let run = prompts.systemRun(for: request)
        let resolution: (method: String, params: Object, physicalID: String)
        do {
            guard let value = try prompts.resolve(request, response: response) else { return true }
            resolution = value
        } catch {
            await offerAgain(origin)
            return true
        }
        do {
            try await refresh(origin)
            guard promptParent(physical) === parent,
                  run.map({ isActiveSystemRun(physical, $0) }) ?? true else { return true }
            _ = try await call(resolution.method, resolution.params)
        } catch DirectHermesError.rpcRejected(let code, _) {
            // 4001: the chat is no longer the one that asked. Its next opening reads what waits.
            if code != 4001 { await offerAgain(origin) }
        } catch {
            return false
        }
        return true
    }

    /// The Gateway took nothing: it had settled the request (another device, Stop, the time ran
    /// out), or it turned the answer down. Hermes ignores a late answer the same way. The card is
    /// gone by now, so whatever the Gateway still waits for in this chat gets a new one.
    private func offerAgain(_ origin: OpenClawSession) async {
        let waiting = await prompts.pending(origin.key, sessionID: origin.id,
                                            presenting: { self.promptParent($0)?.id },
                                            systemRun: isActiveSystemRun, call: promptLists)
        publish?(waiting.map(Wire.request))
    }
}
