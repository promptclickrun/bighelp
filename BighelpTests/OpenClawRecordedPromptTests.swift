import Foundation
import Testing
@testable import Bighelp

/// What the bot asks, as an OpenClaw 2026.12.22 Gateway sent it. The frames and refusals below were
/// recorded from a real Gateway. Four things differ: the expiry (moved to the future), the socket
/// sequence (removed), the working folder (a made-up path) and the chat (one key and ID for all).
@MainActor
struct OpenClawRecordedPromptTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    static let key = "agent:main:bighelp:f1d6cd23-2fe2-4c67-a046-c238085fda0f"
    static let sessionID = "43920101-0cfb-4fd1-bcd3-ae3a34a261ff"

    static let execRequested = #"""
    {"type":"event","event":"exec.approval.requested","payload":{"approvalKind":"exec","id":"620bd668-2248-4671-a8fe-70f54fee536b","request":{"command":"touch ops-allow-once.txt","acceptsNote":true,"systemRunBinding":null,"systemRunPlan":null,"cwd":"/home/sample/workspace","nodeId":null,"host":"gateway","security":"allowlist","ask":"on-miss","warningText":null,"scope":null,"commandAnalysis":{"commandCount":1,"nestedCommandCount":0,"riskKinds":[],"warningLines":[]},"unavailableDecisions":["allow-always"],"allowedDecisions":["allow-once","deny"],"agentId":"main","resolvedPath":"/usr/bin/touch","sessionKey":"agent:main:bighelp:f1d6cd23-2fe2-4c67-a046-c238085fda0f","sessionId":null,"runId":"4098fc9a-54d1-4e93-b4cb-71270f330cd4","toolCallId":"call_fake_2","turnSourceChannel":"webchat","turnSourceTo":"agent:main:bighelp:f1d6cd23-2fe2-4c67-a046-c238085fda0f","turnSourceAccountId":null,"turnSourceThreadId":null,"cronExecutionSource":null,"cronOperationBinding":null},"createdAtMs":1798509423229,"expiresAtMs":1798511223229},"seq":18,"recipientProfileId":"gateway-owner"}
    """#
    /// Stop while the approval waited.
    static let execClosedByStop = #"""
    {"type":"event","event":"exec.approval.resolved","payload":{"id":"620bd668-2248-4671-a8fe-70f54fee536b","decision":"deny","resolvedBy":"approval-scope-closed","ts":1798509658290},"seq":49,"recipientProfileId":"gateway-owner"}
    """#
    static let twoQuestions = #"""
    {"type":"event","event":"question.requested","payload":{"id":"ask_ae3e3638c0f9e8846bf4b7923e80a04b","questions":[{"questionId":"days","header":"Days","question":"Which days?","options":[{"label":"Mon"},{"label":"Tue"},{"label":"Wed"}],"multiSelect":true,"isOther":true},{"questionId":"size","header":"Size","question":"Which size?","options":[{"label":"Small"},{"label":"Large"}],"isOther":true}],"agentId":"main","sessionKey":"agent:main:bighelp:f1d6cd23-2fe2-4c67-a046-c238085fda0f","runId":"ca92f8d3-c71b-4f10-8324-5fec5ce6831b","createdAtMs":1798509587881,"expiresAtMs":1798510487881,"status":"pending"},"seq":40,"recipientProfileId":"gateway-owner"}
    """#
    static let secretQuestion = #"""
    {"type":"event","event":"question.requested","payload":{"id":"ask_d5f9a3491e2e1e4bf70c9a2ca6787cda","questions":[{"questionId":"secret_value","header":"API key","question":"Provide the secret for OPS_SAMPLE_KEY.","options":[],"isSecret":true,"secretStore":{"name":"OPS_SAMPLE_KEY","kind":"secret","allowedHosts":["api.example.com"],"reason":"sample probe"}}],"agentId":"main","sessionKey":"agent:main:bighelp:f1d6cd23-2fe2-4c67-a046-c238085fda0f","runId":"d1e6243a-b60a-4677-bd2b-947c16338507","createdAtMs":1798509624551,"expiresAtMs":1798510524551,"status":"pending"},"seq":121,"recipientProfileId":"gateway-owner"}
    """#
    static let manualStep = #"""
    {"type":"event","event":"question.requested","payload":{"id":"ask_8fea409fde690e45a3046793c75e6e3b","questions":[{"questionId":"required_action","header":"Manual step","question":"Sign-in needed\n\nSign in to the sample site, then continue.\n\nhttps://example.com/login","url":"https://example.com/login","options":[{"label":"Ready to recheck"},{"label":"Stop this task"}],"isOther":false}],"agentId":"main","sessionKey":"agent:main:bighelp:f1d6cd23-2fe2-4c67-a046-c238085fda0f","runId":"2b90c504-2cf5-40dc-aabd-dbe76fab7420","createdAtMs":1798509622971,"expiresAtMs":1798510522971,"status":"pending"},"seq":95,"recipientProfileId":"gateway-owner"}
    """#
    static let pluginRequested = #"""
    {"type":"event","event":"plugin.approval.requested","payload":{"approvalKind":"plugin","id":"plugin:e23c7b23-5467-4b35-b0b8-3d388b5392c7","request":{"pluginId":"ops-approval","title":"List the chats","description":"Read the list of chats on this Gateway.","scope":null,"detail":null,"severity":"warning","toolName":"sessions_list","toolCallId":"call_fake_4","allowedDecisions":["allow-once","allow-always","deny"],"agentId":"main","sessionKey":"agent:main:bighelp:f1d6cd23-2fe2-4c67-a046-c238085fda0f","runId":"af856236-e280-4646-9745-2d5af05132ae","turnSourceChannel":"webchat","turnSourceTo":"agent:main:bighelp:f1d6cd23-2fe2-4c67-a046-c238085fda0f","turnSourceAccountId":null,"turnSourceThreadId":null},"createdAtMs":1798511173707,"expiresAtMs":1798511293707},"seq":41,"recipientProfileId":"gateway-owner"}
    """#
    /// Nobody answered in time.
    static let pluginRanOut = #"""
    {"type":"event","event":"plugin.approval.resolved","payload":{"id":"plugin:e23c7b23-5467-4b35-b0b8-3d388b5392c7","decision":"deny","resolvedBy":null,"ts":1798511356339},"seq":70,"recipientProfileId":"gateway-owner"}
    """#
    static let questionExpired = #"""
    {"type":"event","event":"question.resolved","payload":{"id":"ask_ae3e3638c0f9e8846bf4b7923e80a04b","status":"expired"},"seq":70,"recipientProfileId":"gateway-owner"}
    """#

    /// What a device that did not send the message is told: the run waits, and for what.
    static let waitsElsewhere = #"""
    {"type":"event","event":"agent","payload":{"runId":"37295140-b1db-41ff-b630-569d3dabaaaf","sessionKey":"agent:main:bighelp:f1d6cd23-2fe2-4c67-a046-c238085fda0f","sessionId":"43920101-0cfb-4fd1-bcd3-ae3a34a261ff","stream":"lifecycle","data":{"phase":"waiting-approval","approvalId":"8c6d44ae-178d-42ab-8446-86665d457082","toolCallId":"call_fake_64","command":"touch ops-watcher.txt","host":"gateway"},"agentId":"main","seq":10,"ts":1798510827135},"seq":13,"recipientProfileId":"gateway-owner"}
    """#

    /// The next thing it is told, once the yes was given. The command itself says nothing until it is done.
    static let waitIsOver = #"""
    {"type":"event","event":"agent","payload":{"runId":"37295140-b1db-41ff-b630-569d3dabaaaf","sessionKey":"agent:main:bighelp:f1d6cd23-2fe2-4c67-a046-c238085fda0f","sessionId":"43920101-0cfb-4fd1-bcd3-ae3a34a261ff","stream":"lifecycle","data":{"phase":"approval-resolved","approvalId":"8c6d44ae-178d-42ab-8446-86665d457082","toolCallId":"call_fake_64"},"agentId":"main","seq":10,"ts":1798510827135},"seq":14,"recipientProfileId":"gateway-owner"}
    """#

    static let runStarted = #"""
    {"type":"event","event":"chat","payload":{"runId":"37295140-b1db-41ff-b630-569d3dabaaaf","sessionKey":"agent:main:bighelp:f1d6cd23-2fe2-4c67-a046-c238085fda0f","agentId":"main","seq":1,"state":"status","phase":"preparing_workspace"},"seq":2,"recipientProfileId":"gateway-owner"}
    """#
    static let runStopped = #"""
    {"type":"event","event":"chat","payload":{"runId":"37295140-b1db-41ff-b630-569d3dabaaaf","sessionKey":"agent:main:bighelp:f1d6cd23-2fe2-4c67-a046-c238085fda0f","agentId":"main","seq":10,"state":"aborted","stopReason":"rpc"},"seq":44,"recipientProfileId":"gateway-owner"}
    """#

    // The Gateway's own words for an answer it does not take.
    static let alreadyResolved = #"{"code":"INVALID_REQUEST","message":"approval already resolved","details":{"reason":"APPROVAL_ALREADY_RESOLVED"}}"#
    static let unknownApproval = #"{"code":"INVALID_REQUEST","message":"unknown or expired approval id","details":{"reason":"APPROVAL_NOT_FOUND","remediation":"Re-request the action; pending approvals are cleared after expiry or restart."}}"#
    static let alreadyAnswered = #"{"code":"INVALID_REQUEST","message":"question 'ask_ae3e3638c0f9e8846bf4b7923e80a04b' is already answered","details":{"reason":"QUESTION_ALREADY_TERMINAL"}}"#
    static let answerNotTaken = #"{"code":"INVALID_REQUEST","message":"question 'size' requires an answer","details":{"reason":"QUESTION_INVALID_ANSWER"}}"#
    static let needsAdmin = #"{"code":"FORBIDDEN","message":"missing scope: operator.admin","details":{"code":"MISSING_SCOPE","missingScope":"operator.admin","requiredScopes":["operator.admin"]}}"#

    static func json(_ text: String) throws -> JSON { try JSONDecoder().decode(JSON.self, from: Data(text.utf8)) }

    /// A recorded event as the socket would hand it over now: still waiting, and next in line.
    static func event(_ text: String) throws -> JSON {
        var frame = try #require(try json(text).object)
        var payload = try #require(frame["payload"]?.object)
        if payload["expiresAtMs"] != nil {
            payload["expiresAtMs"] = .integer(Int(Date.now.timeIntervalSince1970 * 1_000) + 600_000)
        }
        frame["payload"] = .object(payload)
        frame["seq"] = nil
        return .object(frame)
    }

    static func payload(_ text: String) throws -> Object {
        try #require(try event(text).object?["payload"]?.object)
    }

    /// Answers each Gateway method with what the real Gateway answered, in order. A refusal goes
    /// through the adapter's own reading of an `ok: false` reply, as it does on the socket.
    @MainActor
    final class Recorded {
        enum Reply {
            case ok(JSON)
            case refused(String)
            case lost
        }
        var replies: [String: [Reply]] = [:]
        var calls: [(method: String, params: Object)] = []
        var published: [DirectHermesWire.Message] = []
        private(set) var gateway: OpenClawGateway!

        init(scopes: [String] = ["operator.read", "operator.write", "operator.approvals", "operator.questions"],
             extraMethods: [String] = []) throws {
            gateway = OpenClawGateway(scope: "recorded") { [unowned self] method, params in
                calls.append((method, params))
                guard var queue = replies[method], !queue.isEmpty else { throw DirectHermesError.invalidResponse }
                let reply = queue.count > 1 ? queue.removeFirst() : queue[0]
                replies[method] = queue
                switch reply {
                case .ok(let value): return value
                case .lost: throw DirectHermesError.timedOut(outcomeUnknown: true)
                case .refused(let error):
                    let frame: JSON = .object(["type": .string("res"), "id": .string("call"), "ok": .boolean(false),
                                               "error": try OpenClawRecordedPromptTests.json(error)])
                    guard case .failure(_, let code, _, let message) = try gateway.receive(frame).first else {
                        throw DirectHermesError.invalidResponse
                    }
                    throw DirectHermesError.rpcRejected(code: code, message: message)
                }
            }
            let methods = ["agents.list", "sessions.list", "sessions.create", "sessions.describe", "sessions.patch",
                           "chat.history", "chat.send", "chat.abort", "config.get", "config.patch",
                           "exec.approval.list", "exec.approval.resolve", "plugin.approval.list",
                           "plugin.approval.resolve", "question.list", "question.resolve"] + extraMethods
            _ = try gateway.receive(.object([
                "type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
                "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                    "auth": .object(["role": .string("operator"), "scopes": .array(scopes.map(JSON.string))]),
                    "features": .object(["methods": .array(methods.map(JSON.string))])])]))
            gateway.publish = { [unowned self] in published += $0 }
            let session = try gateway.remember(row, profile: "default")
            session.attached = true
            // This active run is identified by the session in the recorded lifecycle event.
            let active = try OpenClawRecordedPromptTests.payload(OpenClawRecordedPromptTests.waitsElsewhere)
            #expect(active["sessionId"] == .string(session.id))
            session.own(try #require(active["runId"]?.string))
            replies["sessions.describe"] = [.ok(.object(["session": .object(row)]))]
            replies["exec.approval.list"] = [.ok(.array([]))]
            replies["plugin.approval.list"] = [.ok(.array([]))]
            replies["question.list"] = [.ok(.object(["questions": .array([])]))]
        }

        var row: Object = ["key": .string(OpenClawRecordedPromptTests.key),
                           "sessionId": .string(OpenClawRecordedPromptTests.sessionID), "agentId": .string("main")]

        func request(_ recorded: String) async throws -> DirectHermesServerRequest {
            try await request(frame: OpenClawRecordedPromptTests.event(recorded))
        }

        func request(frame: JSON) async throws -> DirectHermesServerRequest {
            let start = published.count
            var messages = try gateway.receive(frame)
            if messages.isEmpty {
                // A key-only prompt is published once its physical session is confirmed.
                for _ in 0..<200 where published.count == start { await Task.yield() }
                messages = Array(published.dropFirst(start))
                published.removeSubrange(start...)
            }
            guard messages.count == 1, case .request(let request) = messages[0] else {
                throw DirectHermesError.invalidResponse
            }
            return request
        }

        var methods: [String] { calls.map(\.method) }
        var requests: [DirectHermesServerRequest] {
            published.compactMap { if case .request(let request) = $0 { request } else { nil } }
        }
    }

    private static let once = DirectHermesServerResponse.result(.object(["choice": .string("once"), "all": .boolean(false)]))

    // Actual system-agent inventory from stock 2026.12.22 and .24. Its `sessionId` is the
    // private delegation session, and the event adds `approvalKind` (inventory omits it).
    private static func systemApprovalPayload() throws -> Object {
        let source = try json(#"{"title":"OpenClaw change","description":"set config agents.defaults.userTimezone to \"America/Chicago\"","command":"set config agents.defaults.userTimezone to \"America/Chicago\"","proposalHash":"7ff8971eb7ebb5f0d33207f99bddf06ff921471f200432ae4a4932c2daf96f6f","allowedDecisions":["allow-once","deny"],"agentId":"main","sessionId":"delegate-8050a8202c375fa9cd833623026553b3","runId":"37295140-b1db-41ff-b630-569d3dabaaaf"}"#)
        var request = try #require(source.object)
        request["sessionKey"] = .string(key)
        return ["id": .string("system-agent:ff13dc48-22f1-41cd-9bab-12a8d46b2a7f"),
                "request": .object(request), "expiresAtMs": .integer(Int(Date.now.timeIntervalSince1970 * 1_000) + 600_000)]
    }

    private func systemRecorded(scopes: [String] = ["operator.read", "operator.write", "operator.approvals"]) throws -> Recorded {
        let recorded = try Recorded(scopes: scopes, extraMethods: ["openclaw.approval.list", "approval.resolve"])
        recorded.row["activeRunIds"] = .array([.string("37295140-b1db-41ff-b630-569d3dabaaaf")])
        recorded.row["hasActiveRun"] = .boolean(true)
        recorded.replies["sessions.describe"] = [.ok(.object(["session": .object(recorded.row)]))]
        recorded.replies["openclaw.approval.list"] = [.ok(.array([.object(try Self.systemApprovalPayload())]))]
        recorded.replies["approval.resolve"] = [.ok(.object(["ok": .boolean(true)]))]
        return recorded
    }

    private static func systemEvent(_ payload: Object) -> JSON {
        var event = payload
        event["approvalKind"] = .string("system-agent")
        return .object(["type": .string("event"), "event": .string("openclaw.approval.requested"), "payload": .object(event)])
    }

    @Test func systemAgentApprovalRendersExactOperationAndResolvesOnlyTheOriginatingRun() async throws {
        let recorded = try systemRecorded()
        let pending = try Self.systemApprovalPayload()
        let request = try await recorded.request(frame: Self.systemEvent(pending))
        #expect(request.sessionID == Self.sessionID)
        let visible = try await card(request)
        #expect(visible.approval?.command == pending["request"]?.object?["description"]?.string)
        #expect(visible.approval?.choices == [.once, .deny])
        #expect(visible.approval?.toolName == "openclaw_setup")
        #expect(try recorded.gateway.receive(Self.systemEvent(pending)).isEmpty)
        for _ in 0..<50 { await Task.yield() }
        #expect(recorded.requests.isEmpty)
        #expect(await recorded.gateway.answer(request, response: Self.once))
        #expect(recorded.calls.last?.method == "approval.resolve")
        #expect(recorded.calls.last?.params == ["id": pending["id"]!, "kind": .string("system-agent"), "decision": .string("allow-once")])
        let count = recorded.calls.count
        #expect(await recorded.gateway.answer(request, response: Self.once))
        #expect(recorded.calls.count == count)
    }

    @Test func systemAgentApprovalReconnectReadsInventoryAndDenyIsExact() async throws {
        let recorded = try systemRecorded()
        let result = try await recorded.gateway.rpc("session.resume", ["session_id": .string(Self.sessionID), "profile": .string("default"), "omit_messages": .boolean(true)])
        #expect(result.object != nil)
        let entries = recorded.gateway.prompts.openRequests(Self.sessionID)
        let entry = try #require(entries.first?.object)
        #expect(entries.count == 1)
        let request = DirectHermesServerRequest(id: try #require(entry["id"]?.string), method: "approval",
                                                params: try #require(entry["params"]?.object))
        _ = try recorded.gateway.receive(Self.systemEvent(try Self.systemApprovalPayload()))
        for _ in 0..<50 { await Task.yield() }
        #expect(recorded.gateway.prompts.openRequests(Self.sessionID).count == 1)
        #expect(await recorded.gateway.answer(request, response: .result(.object(["choice": .string("deny"), "all": .boolean(false)]))))
        #expect(recorded.calls.last?.method == "approval.resolve")
        #expect(recorded.calls.last?.params["decision"] == .string("deny"))
        #expect(recorded.gateway.prompts.openRequests(Self.sessionID).isEmpty)
    }

    @Test func delegatedApprovalCannotSurviveAnotherChatRunOrScope() async throws {
        let original = try Self.systemApprovalPayload()
        for invalid in ["other-run", "other-chat", "expired", "wrong-scope"] {
            let recorded = try systemRecorded(scopes: invalid == "wrong-scope" ? ["operator.read", "operator.write"] : ["operator.read", "operator.approvals"])
            var payload = original
            var source = try #require(payload["request"]?.object)
            if invalid == "other-run" { source["runId"] = .string("run-from-another-chat") }
            if invalid == "other-chat" { source["sessionKey"] = .string("agent:main:other-chat") }
            if invalid == "expired" { payload["expiresAtMs"] = .integer(1) }
            payload["request"] = .object(source)
            #expect(try recorded.gateway.receive(Self.systemEvent(payload)).isEmpty)
            for _ in 0..<50 { await Task.yield() }
            #expect(recorded.requests.isEmpty)
            #expect(recorded.gateway.prompts.openRequests(Self.sessionID).isEmpty)
        }
        let recorded = try systemRecorded()
        let prompt = try await recorded.request(frame: Self.systemEvent(original))
        recorded.row["activeRunIds"] = .array([.string("replacement-run")])
        recorded.replies["sessions.describe"] = [.ok(.object(["session": .object(recorded.row)]))]
        #expect(await recorded.gateway.answer(prompt, response: Self.once))
        #expect(!recorded.methods.contains("approval.resolve"))
    }

    @Test func concurrentDelegatedPromptsStayInTheirOwnChatsAndRetireOnRefresh() async throws {
        let recorded = try systemRecorded()
        let firstPayload = try Self.systemApprovalPayload()
        let first = try await recorded.request(frame: Self.systemEvent(firstPayload))
        let otherKey = "agent:main:bighelp:8a41eee4-2519-4711-b50a-b82c32fd38fa"
        let otherID = "40e6f153-3ab6-40c0-b828-d75415337033"
        let otherRun = "d6818679-8093-4da8-8b77-5cbf836638fd"
        let otherRow: Object = ["key": .string(otherKey), "sessionId": .string(otherID), "agentId": .string("main"),
                                "activeRunIds": .array([.string(otherRun)]), "hasActiveRun": .boolean(true)]
        let other = try recorded.gateway.remember(otherRow, profile: "default")
        other.attached = true
        recorded.replies["sessions.describe"] = [.ok(.object(["session": .object(otherRow)]))]
        var secondPayload = firstPayload
        var otherSource = try #require(secondPayload["request"]?.object)
        otherSource["sessionKey"] = .string(otherKey)
        otherSource["runId"] = .string(otherRun)
        otherSource["sessionId"] = .string("delegate-047b30b2d46565f13cc22742dcc226bf")
        secondPayload["request"] = .object(otherSource)
        secondPayload["id"] = .string("system-agent:d96f7565-1351-4e2a-b01f-7acefdc9af36")
        let second = try await recorded.request(frame: Self.systemEvent(secondPayload))
        #expect(first.sessionID == Self.sessionID && second.sessionID == otherID)
        #expect(recorded.gateway.prompts.openRequests(Self.sessionID).count == 1)
        #expect(recorded.gateway.prompts.openRequests(otherID).count == 1)
        var stopped = otherRow
        stopped["hasActiveRun"] = .boolean(false)
        stopped["activeRunIds"] = .array([])
        recorded.replies["sessions.describe"] = [.ok(.object(["session": .object(stopped)]))]
        try await recorded.gateway.refresh(other)
        #expect(recorded.gateway.prompts.openRequests(otherID).isEmpty)
        #expect(recorded.gateway.prompts.openRequests(Self.sessionID).count == 1)
        #expect(recorded.published.contains { message in
            if case .event(let event) = message { return event.type == "request.cancel" && event.payload["id"] == .string(second.id) }
            return false
        })
        #expect(await recorded.gateway.answer(second, response: Self.once))
        #expect(!recorded.methods.contains("approval.resolve"))
    }

    @Test func systemAgentResolutionCancelsTheCardAndNeverAllowsPermanentGrant() async throws {
        let recorded = try systemRecorded()
        let payload = try Self.systemApprovalPayload()
        let prompt = try await recorded.request(frame: Self.systemEvent(payload))
        #expect(await recorded.gateway.answer(prompt, response: .result(.object(["choice": .string("always"), "all": .boolean(false)]))))
        #expect(!recorded.methods.contains("approval.resolve"))
        let refreshed = try #require(recorded.requests.last)
        #expect(refreshed.id != prompt.id)
        let resolution: JSON = .object(["type": .string("event"), "event": .string("openclaw.approval.resolved"),
                                       "payload": .object(["id": payload["id"]!, "decision": .string("deny")])])
        let messages = try recorded.gateway.receive(resolution)
        guard case .event(let cancelled) = try #require(messages.first) else { throw DirectHermesError.invalidResponse }
        #expect(cancelled.type == "request.cancel" && cancelled.payload["id"] == .string(refreshed.id))
        #expect(recorded.gateway.prompts.openRequests(Self.sessionID).isEmpty)
    }

    @Test func aLateAnswerTheGatewayRefusesKeepsTheConnection() async throws {
        for refusal in [Self.alreadyResolved, Self.unknownApproval] {
            let recorded = try Recorded()
            let approval = try await recorded.request(Self.execRequested)
            recorded.replies["exec.approval.resolve"] = [.refused(refusal)]
            #expect(await recorded.gateway.answer(approval, response: Self.once))
            #expect(recorded.methods.prefix(3) == ["sessions.describe", "sessions.describe", "exec.approval.resolve"])
            #expect(recorded.requests.isEmpty)
            #expect(recorded.gateway.prompts.openRequests(Self.sessionID).isEmpty)
        }
    }

    @Test func anAnswerTheGatewayTurnsDownShowsTheQuestionAgain() async throws {
        let recorded = try Recorded()
        let asked = try await recorded.request(Self.twoQuestions)
        recorded.replies["question.resolve"] = [.refused(Self.answerNotTaken), .ok(.object(["status": .string("answered")]))]
        recorded.replies["question.list"] = [.ok(.object(["questions": .array([.object(try Self.payload(Self.twoQuestions))])]))]
        let answers: Object = ["days": .string(#"["Mon","Wed"]"#), "size": .string("Large")]
        #expect(await recorded.gateway.answer(asked, response: .result(.object(["answers": .object(answers)]))))
        let again = try #require(recorded.requests.first)
        #expect(recorded.requests.count == 1)
        #expect(again.id != asked.id)
        #expect(again.method == "clarify" && again.sessionID == Self.sessionID)
        #expect(again.params["questions"]?.array?.count == 2)
        // The card that came back is answered like any other.
        #expect(await recorded.gateway.answer(again, response: .result(.object(["answers": .object(answers)]))))
        #expect(recorded.calls.last?.method == "question.resolve")
        #expect(recorded.calls.last?.params["answers"]?.object?["answers"]?.object?["days"] == .array([.string("Mon"), .string("Wed")]))
        #expect(recorded.requests.count == 1)
    }

    @Test func anAnswerTheRequestNeverOfferedBringsTheCardBack() async throws {
        let recorded = try Recorded()
        let approval = try await recorded.request(Self.execRequested)
        #expect(approval.params["choices"] == .array([.string("once"), .string("deny")]))
        recorded.replies["exec.approval.list"] = [.ok(.array([.object(try Self.payload(Self.execRequested))]))]
        let always = DirectHermesServerResponse.result(.object(["choice": .string("always"), "all": .boolean(false)]))
        #expect(await recorded.gateway.answer(approval, response: always))
        #expect(!recorded.methods.contains("exec.approval.resolve"))
        let again = try #require(recorded.requests.first)
        #expect(again.id != approval.id && again.params["command"] == approval.params["command"])
    }

    @Test func anAnswerWithNoReplyStillNeedsANewConnection() async throws {
        let recorded = try Recorded()
        let approval = try await recorded.request(Self.execRequested)
        recorded.replies["exec.approval.resolve"] = [.lost]
        #expect(await recorded.gateway.answer(approval, response: Self.once) == false)
    }

    @Test func anAnswerForAChatThatWasReplacedGoesNowhere() async throws {
        let recorded = try Recorded()
        let approval = try await recorded.request(Self.execRequested)
        var replaced = recorded.row
        replaced["sessionId"] = .string("5a1e8b75-3895-43b4-8a31-675e426b7144")
        recorded.replies["sessions.describe"] = [.ok(.object(["session": .object(replaced)]))]
        #expect(await recorded.gateway.answer(approval, response: Self.once))
        #expect(recorded.methods == ["sessions.describe", "sessions.describe"])
        #expect(recorded.requests.isEmpty)
    }

    @Test func aCommandThatWaitsForAnotherDevicesYesSaysSoOnItsRow() async throws {
        // The Gateway asks only the device that sent the message (and devices paired to manage it).
        // Another device reads an empty list and gets no request, only this lifecycle event.
        let watcher = try Recorded()
        _ = try watcher.gateway.receive(try Self.event(Self.runStarted))
        #expect(try watcher.gateway.receive(try Self.event(Self.waitsElsewhere)).isEmpty)
        for _ in 0..<100 where watcher.published.isEmpty { await Task.yield() }
        guard case .event(let note) = try #require(watcher.published.first) else { throw DirectHermesError.invalidResponse }
        #expect(watcher.published.count == 1 && watcher.methods == ["exec.approval.list"])
        #expect(note.type == "tool.progress" && note.sessionID == Self.sessionID)
        #expect(note.payload["tool_id"] == .string("call_fake_64") && note.payload["name"] == .string("terminal"))
        #expect(note.payload["args"] == .object(["command": .string("touch ops-watcher.txt")]))
        #expect(note.payload["context"]?.string?.contains("the device that sent") == true)

        // The device that was asked has the card, in either order of the two events.
        var listed = try Self.payload(Self.execRequested)
        listed["id"] = .string("8c6d44ae-178d-42ab-8446-86665d457082")
        let asked = try Recorded()
        asked.replies["exec.approval.list"] = [.ok(.array([.object(listed)]))]
        _ = try asked.gateway.receive(try Self.event(Self.runStarted))
        _ = try asked.gateway.receive(try Self.event(Self.waitsElsewhere))
        var requested = try #require(try Self.event(Self.execRequested).object)
        requested["payload"] = .object(listed)
        _ = try await asked.request(frame: .object(requested))
        _ = try asked.gateway.receive(try Self.event(Self.waitsElsewhere))
        for _ in 0..<100 { await Task.yield() }
        #expect(asked.published.isEmpty)

        // Stopped before the list came back: no line for a row nothing would ever finish.
        let stopped = try Recorded()
        _ = try stopped.gateway.receive(try Self.event(Self.runStarted))
        _ = try stopped.gateway.receive(try Self.event(Self.waitsElsewhere))
        _ = try stopped.gateway.receive(try Self.event(Self.runStopped))
        for _ in 0..<100 { await Task.yield() }
        #expect(stopped.published.isEmpty)
    }

    /// The command then runs, for minutes at times. Its row must not go on saying that it waits.
    @Test func theLineGoesOnceTheOtherDeviceAnswered() async throws {
        let watcher = try Recorded()
        _ = try watcher.gateway.receive(try Self.event(Self.runStarted))
        _ = try watcher.gateway.receive(try Self.event(Self.waitsElsewhere))
        for _ in 0..<100 where watcher.published.isEmpty { await Task.yield() }
        _ = try watcher.gateway.receive(try Self.event(Self.waitIsOver))
        guard case .event(let cleared) = try #require(watcher.published.last) else { throw DirectHermesError.invalidResponse }
        #expect(watcher.published.count == 2 && cleared.type == "tool.progress")
        #expect(cleared.payload["tool_id"] == .string("call_fake_64") && cleared.payload["context"] == .string(""))
        #expect(cleared.payload["args"] == .object(["command": .string("touch ops-watcher.txt")]))
        _ = try watcher.gateway.receive(try Self.event(Self.waitIsOver))
        #expect(watcher.published.count == 2)

        // Answered before this device had looked: no line at all.
        let late = try Recorded()
        _ = try late.gateway.receive(try Self.event(Self.runStarted))
        _ = try late.gateway.receive(try Self.event(Self.waitsElsewhere))
        _ = try late.gateway.receive(try Self.event(Self.waitIsOver))
        for _ in 0..<100 { await Task.yield() }
        #expect(late.published.isEmpty)
    }

    /// The Gateway can say that the run waits after the person has answered: the card is gone by then, and so
    /// is the request from the Gateway's list.
    @Test func aDeviceThatAnsweredAtOnceNeverReadsThatItWaitsForAnother() async throws {
        let asked = try Recorded()
        _ = try asked.gateway.receive(try Self.event(Self.runStarted))
        var listed = try Self.payload(Self.execRequested)
        listed["id"] = .string("8c6d44ae-178d-42ab-8446-86665d457082")
        var requested = try #require(try Self.event(Self.execRequested).object)
        requested["payload"] = .object(listed)
        let request = try await asked.request(frame: .object(requested))
        asked.replies["exec.approval.resolve"] = [.ok(.object(["ok": .boolean(true)]))]
        #expect(await asked.gateway.answer(request, response: .result(.object(["choice": .string("once"), "all": .boolean(false)]))))
        _ = try asked.gateway.receive(try Self.event(Self.waitsElsewhere))
        for _ in 0..<100 { await Task.yield() }
        #expect(asked.published.isEmpty)
    }

    /// The card the chat draws for a request, as the app's prompt store reads it.
    private func card(_ request: DirectHermesServerRequest) async throws -> DirectHermesPrompt {
        let identity = NSObject()
        let connection = DirectHermesPromptConnection(
            owner: UUID(), principalIdentity: "host", clientIdentity: ObjectIdentifier(identity),
            transportGeneration: .init(UUID())
        )
        let store = DirectHermesPromptStore()
        store.beginConnection(connection)
        defer { store.retireConnection(connection) }
        try store.bind(profile: "default", runtimeID: Self.sessionID, visibleSessionID: "chat", connection: connection)
        try store.setContract(.serverRequests, legacy: [], hostIdentity: "host", profile: "default",
                              runtimeID: Self.sessionID, visibleSessionID: "chat")
        let task = Task { await store.handle(request, connection: connection) }
        for _ in 0..<100 where store.waitingPrompts().isEmpty { await Task.yield() }
        let card = try #require(store.waitingPrompts().first)
        task.cancel()
        return card
    }

    @Test func everyKindOfRealRequestBecomesACardAndSettlesOnce() async throws {
        let recorded = try Recorded()
        // An exec approval: this Gateway offers once and deny, and marks always unavailable.
        let exec = try await recorded.request(Self.execRequested)
        let execCard = try await card(exec)
        #expect(execCard.approval?.command == "touch ops-allow-once.txt")
        #expect(execCard.approval?.choices == [.once, .deny])
        // A plugin's approval, with always offered.
        let plugin = try await recorded.request(Self.pluginRequested)
        #expect(plugin.params["command"] == .string("List the chats"))
        #expect(plugin.params["choices"] == .array([.string("once"), .string("always"), .string("deny")]))
        recorded.replies["plugin.approval.resolve"] = [.ok(.object(["ok": .boolean(true)]))]
        let always = DirectHermesServerResponse.result(.object(["choice": .string("always"), "all": .boolean(false)]))
        #expect(await recorded.gateway.answer(plugin, response: always))
        #expect(recorded.calls.last?.params == ["id": .string("plugin:e23c7b23-5467-4b35-b0b8-3d388b5392c7"),
                                                "decision": .string("allow-always")])
        // Stop retires the exec card, with the Gateway's own event.
        guard case .event(let stopped) = try #require(try recorded.gateway.receive(try Self.event(Self.execClosedByStop)).first) else {
            throw DirectHermesError.invalidResponse
        }
        #expect(try DirectHermesWire.cancellation(in: stopped).id == exec.id)

        // A manual step: two answers, no typing.
        let step = try await recorded.request(Self.manualStep)
        let stepQuestion = try #require(try await card(step).clarification?.questions.first)
        #expect(stepQuestion.choices == ["Ready to recheck", "Stop this task"] && !stepQuestion.allowsCustomResponse)
        #expect(stepQuestion.gatewayInput?["url"] == .string("https://example.com/login"))
        recorded.replies["question.resolve"] = [.ok(.object(["status": .string("answered")]))]
        #expect(await recorded.gateway.answer(step, response: .result(.object(["answer": .string("Ready to recheck")]))))
        #expect(recorded.calls.last?.params["answers"]?.object?["answers"]?.object?["required_action"] == .array([.string("Ready to recheck")]))

        // Two questions at once, and the time running out on them.
        let batch = try await recorded.request(Self.twoQuestions)
        let questions = try #require(try await card(batch).clarification?.questions)
        #expect(questions.map(\.choices) == [["Mon", "Tue", "Wed"], ["Small", "Large"]])
        #expect(questions.map(\.isMultiSelect) == [true, false] && questions.allSatisfy(\.allowsCustomResponse))
        guard case .event(let expired) = try #require(try recorded.gateway.receive(try Self.event(Self.questionExpired)).first) else {
            throw DirectHermesError.invalidResponse
        }
        #expect(try DirectHermesWire.cancellation(in: expired).id == batch.id)
        #expect(recorded.gateway.prompts.openRequests(Self.sessionID).isEmpty)
    }

    @Test func aPluginApprovalNobodyAnsweredLeavesWithItsTimeLimit() async throws {
        let recorded = try Recorded()
        let plugin = try await recorded.request(Self.pluginRequested)
        guard case .event(let gone) = try #require(try recorded.gateway.receive(try Self.event(Self.pluginRanOut)).first) else {
            throw DirectHermesError.invalidResponse
        }
        #expect(try DirectHermesWire.cancellation(in: gone).id == plugin.id)
    }

    @Test func aSecretAskedOverAPlainConnectionShowsACardThatCanOnlySkip() async throws {
        for skip in [DirectHermesServerResponse.result(.object(["answer": .string("Skip")])), .result(.object([:]))] {
            let recorded = try Recorded()
            #expect(recorded.gateway.prompts.secureTransport == false)
            let asked = try await recorded.request(Self.secretQuestion)
            let question = try #require(try await card(asked).clarification?.questions.first)
            #expect(question.question.contains("OPS_SAMPLE_KEY") && question.question.contains("sample probe"))
            #expect(question.question.contains("api.example.com"))
            #expect(question.choices == ["Skip"])
            // No field of any kind: nothing typed here may reach the Gateway over this connection.
            #expect(question.gatewayInput == nil && !question.allowsCustomResponse)
            #expect(!ClarificationAnswers.acceptsOwnWords([question.answerShape]))
            recorded.replies["question.resolve"] = [.ok(.object(["status": .string("cancelled")]))]
            #expect(await recorded.gateway.answer(asked, response: skip))
            #expect(recorded.calls.last?.method == "question.resolve")
            #expect(recorded.calls.last?.params == ["id": .string("ask_d5f9a3491e2e1e4bf70c9a2ca6787cda"), "cancel": .boolean(true)])
        }
        // Whatever the card sends back, a secret never leaves over a plain connection.
        let recorded = try Recorded()
        let asked = try await recorded.request(Self.secretQuestion)
        recorded.replies["question.resolve"] = [.ok(.object(["status": .string("cancelled")]))]
        #expect(await recorded.gateway.answer(asked, response: .result(.object(["answer": .string("sample-value-123")]))))
        #expect(!String(describing: recorded.calls).contains("sample-value-123"))
        #expect(recorded.calls.last?.params["cancel"] == .boolean(true))
    }

    @Test func aSecretAskedOverAPrivateConnectionIsAnsweredInItsOwnField() async throws {
        let recorded = try Recorded()
        recorded.gateway.prompts.secureTransport = true
        let asked = try await recorded.request(Self.secretQuestion)
        let question = try #require(try await card(asked).clarification?.questions.first)
        #expect(question.gatewayInput?["isSecret"] == .boolean(true) && question.choices.isEmpty)
        recorded.replies["question.resolve"] = [.ok(try Self.json(#"{"status":"answered","answers":{"answers":{"secret_value":["stored"]}}}"#))]
        #expect(await recorded.gateway.answer(asked, response: .result(.object(["answer": .string("  sample-value-123 ")]))))
        // The shape the real Gateway stored a value from.
        #expect(recorded.calls.last?.params == [
            "id": .string("ask_d5f9a3491e2e1e4bf70c9a2ca6787cda"),
            "answers": .object(["answers": .object(["secret_value": .array([.string("  sample-value-123 ")])])]),
            "secretStoreAllowedHosts": .array([.string("api.example.com")])])
    }
}

/// YOLO for one chat and a bot's Approvals setting, against the replies a real Gateway gave.
extension OpenClawRecordedPromptTests {
    private static let patched = #"{"ok":true,"key":"agent:main:bighelp:f1d6cd23-2fe2-4c67-a046-c238085fda0f","entry":{"sessionId":"43920101-0cfb-4fd1-bcd3-ae3a34a261ff","permissionMode":"full","fullAccessConsentSessionId":"43920101-0cfb-4fd1-bcd3-ae3a34a261ff"}}"#
    private static let cleared = #"{"ok":true,"key":"agent:main:bighelp:f1d6cd23-2fe2-4c67-a046-c238085fda0f","entry":{"sessionId":"43920101-0cfb-4fd1-bcd3-ae3a34a261ff"}}"#
    private static let roster = #"{"defaultId":"main","ownership":"explicit","agents":[{"id":"main","name":"Main","model":{"primary":"fake/fake-model"},"defaultPermissionMode":"guarded"},{"id":"helper","name":"helper","model":{"primary":"fake/fake-model"},"defaultPermissionMode":"guarded"}]}"#
    private static let config = #"{"exists":true,"valid":true,"hash":"hmac-sha256:v1:Wc1LaWH5L4KlrYZa5f5Erabu3_nKwpO4fwSetfztK-U","issues":[],"configRevisionHash":"hmac-sha256:v1:jmeDsWk9K-Az-5cQv6bchg06mP1ZW68w_Y992ET9OBU","appliedConfigHash":"hmac-sha256:v1:jmeDsWk9K-Az-5cQv6bchg06mP1ZW68w_Y992ET9OBU"}"#
    private static let configPatched = #"{"ok":true,"hash":"hmac-sha256:v1:uIYeCwMdbW_ZxKTqvixCcCria4F_MWWmDOWKIc6rZs0","changedPaths":["agents.entries.helper.tools"],"sentinel":{"persisted":true,"payload":{"kind":"config-patch","status":"ok","stats":{"mode":"config.patch","requiresRestart":false}}}}"#
    private static let admin = ["operator.read", "operator.write", "operator.approvals", "operator.questions", "operator.admin"]

    private func yolo(_ gateway: OpenClawGateway, _ value: String) async throws -> JSON {
        try await gateway.rpc("config.set", ["profile": .string("default"), "session_id": .string(Self.sessionID),
                                             "key": .string("yolo"), "value": .string(value), "scope": .string("session")])
    }

    @Test func yoloGivesOneChatFullAccessAndTakesItBack() async throws {
        let recorded = try Recorded(scopes: Self.admin)
        var full = recorded.row
        full["permissionMode"] = .string("full")
        recorded.replies["sessions.patch"] = [.ok(try Self.json(Self.patched)), .ok(try Self.json(Self.cleared))]
        recorded.replies["sessions.describe"] = [.ok(.object(["session": .object(full)]))]
        // What Hermes answers for `config.set yolo`: "1" for on.
        #expect(try await yolo(recorded.gateway, "on").object?["value"] == .string("1"))
        let patch = try #require(recorded.calls.first { $0.method == "sessions.patch" })
        #expect(patch.params == ["key": .string(Self.key), "expectedSessionId": .string(Self.sessionID),
                                 "permissionMode": .string("full")])

        recorded.replies["sessions.describe"] = [.ok(.object(["session": .object(full)])),
                                                 .ok(.object(["session": .object(recorded.row)]))]
        #expect(try await yolo(recorded.gateway, "off").object?["value"] == .string("0"))
        #expect(recorded.calls.last { $0.method == "sessions.patch" }?.params["permissionMode"] == JSON.null)
    }

    @Test func yoloOffLeavesAModeSomeoneElseChose() async throws {
        let recorded = try Recorded(scopes: Self.admin)
        var guarded = recorded.row
        guarded["permissionMode"] = .string("guarded")
        recorded.replies["sessions.describe"] = [.ok(.object(["session": .object(guarded)]))]
        #expect(try await yolo(recorded.gateway, "off").object?["value"] == .string("0"))
        #expect(!recorded.methods.contains("sessions.patch"))
    }

    @Test func yoloSaysWhyAPairingWithoutManageCannotTurnItOn() async throws {
        let recorded = try Recorded()
        recorded.replies["sessions.patch"] = [.refused(Self.needsAdmin)]
        do {
            _ = try await yolo(recorded.gateway, "on")
            Issue.record("A pairing without Manage this Gateway turned YOLO on")
        } catch DirectHermesError.rpcRejected(let code, let message) {
            #expect(code == 4030)
            #expect(message.text?.contains("Manage this Gateway") == true)
        }
        #expect(!recorded.methods.contains("sessions.patch"))
    }

    private func configRequest(_ method: DirectHermesHTTPRequest.Method, mode: String? = nil) -> DirectHermesHTTPRequest {
        guard let mode else {
            return .init(path: "/api/config", method: method, query: [URLQueryItem(name: "profile", value: "helper")])
        }
        return .init(path: "/api/config", method: method, body: [
            "profile": .string("helper"), "config": .object(["approvals": .object(["mode": .string(mode)])])])
    }

    @Test func aBotsApprovalsSettingReadsAndSavesItsExecMode() async throws {
        let recorded = try Recorded(scopes: Self.admin)
        recorded.replies["agents.list"] = [.ok(try Self.json(Self.roster))]
        recorded.replies["config.get"] = [.ok(try Self.json(Self.config))]
        recorded.replies["config.patch"] = [.ok(try Self.json(Self.configPatched))]
        // `ask` reads back as the posture "guarded": Hermes' Manual.
        let read = try await recorded.gateway.http(configRequest(.get))
        #expect(read.object?["approvals"] == .object(["mode": .string("manual")]))
        #expect(read.object?["agent"]?.object?["reasoning_effort"] != nil)

        for (mode, exec) in [("off", "full"), ("smart", "auto"), ("manual", "ask")] {
            let saved = try await recorded.gateway.http(configRequest(.put, mode: mode))
            #expect(saved.object?["ok"] == .boolean(true))
            let patch = try #require(recorded.calls.last { $0.method == "config.patch" })
            #expect(patch.params["baseHash"] == .string("hmac-sha256:v1:Wc1LaWH5L4KlrYZa5f5Erabu3_nKwpO4fwSetfztK-U"))
            let raw = try Self.json(try #require(patch.params["raw"]?.string))
            #expect(raw == .object(["agents": .object(["entries": .object(["helper": .object([
                "tools": .object(["exec": .object(["mode": .string(exec)])])])])])]))
        }
        // Only this one setting is saved here; anything else is still not a Gateway route.
        await #expect(throws: DirectHermesError.rpcRejected(code: -32601)) {
            _ = try await recorded.gateway.http(.init(path: "/api/config", method: .put, body: [
                "profile": .string("helper"), "config": .object(["timezone": .string("Europe/Paris")])]))
        }
    }

    @Test func theApprovalsSettingIsOnlyThereWhenItCanBeSaved() async throws {
        let plain = try Recorded()
        plain.replies["agents.list"] = [.ok(try Self.json(Self.roster))]
        #expect(try await plain.gateway.http(configRequest(.get)).object?["approvals"] == nil)
        await #expect(throws: DirectHermesError.rpcRejected(code: -32601)) {
            _ = try await plain.gateway.http(self.configRequest(.put, mode: "off"))
        }
        #expect(!plain.methods.contains("config.patch"))

        // A posture that is none of the three (an allowlist with no asking) shows no row to mislead.
        let admin = try Recorded(scopes: Self.admin)
        admin.replies["agents.list"] = [.ok(try Self.json(Self.roster.replacingOccurrences(of: #","defaultPermissionMode":"guarded""#, with: "")))]
        #expect(try await admin.gateway.http(configRequest(.get)).object?["approvals"] == nil)
    }
}
