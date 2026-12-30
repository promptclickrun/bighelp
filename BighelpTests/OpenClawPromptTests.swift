import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawPromptTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]
    private let key = "agent:main:chat"
    private let runtime = "local-runtime"
    private var expires: JSON { .integer(Int(Date.now.timeIntervalSince1970 * 1_000) + 60_000) }

    private var exec: Object {
        ["id": .string("remote"), "approvalKind": .string("exec"), "expiresAtMs": expires,
         "request": .object(["command": .string("echo Bighelp"), "sessionKey": .string(key),
                             "commandArgv": .array([.string("private argument")]),
                             "host": .string("gateway"), "warningText": .string("Check host"),
                             "allowedDecisions": .array([.string("allow-once"), .string("allow-always"), .string("deny")])])]
    }

    private var city: Object {
        ["questionId": .string("city"), "header": .string("Trip"), "question": .string("Which city?"),
         "options": .array([.object(["label": .string("Rome"), "value": .string("roma")]),
                            .object(["label": .string("Paris")])])]
    }

    private func question(_ rows: [Object]) -> Object {
        ["id": .string("remote"), "sessionKey": .string(key), "status": .string("pending"),
         "expiresAtMs": expires, "questions": .array(rows.map(JSON.object))]
    }

    private func receive(_ bridge: OpenClawPrompts, _ name: String, _ fields: Object) -> [DirectHermesWire.Message] {
        bridge.receive(name, payload: fields) { $0 == key ? runtime : nil }
    }

    private func request(_ bridge: OpenClawPrompts, _ name: String, _ fields: Object) throws -> DirectHermesServerRequest {
        let messages = receive(bridge, name, fields)
        #expect(messages.count == 1)
        guard case .request(let request) = messages.first else { throw DirectHermesError.invalidResponse }
        return request
    }

    @Test func execUsesOnlyTheDisplayedCommandAndExactAdvertisedDecision() throws {
        for (choice, decision) in [("once", "allow-once"), ("always", "allow-always"), ("deny", "deny")] {
            let bridge = OpenClawPrompts()
            let prompt = try request(bridge, "exec.approval.requested", exec)
            #expect(prompt.method == "approval")
            #expect(prompt.sessionID == runtime)
            #expect(prompt.params["request_id"] == .string("remote"))
            #expect(prompt.params["choices"] == .array([.string("once"), .string("always"), .string("deny")]))
            #expect(prompt.params["description"]?.string?.contains("Check host") == true)
            #expect(!String(describing: prompt.params).contains("private argument"))
            let answer = DirectHermesServerResponse.result(.object(["choice": .string(choice), "all": .boolean(false)]))
            let call = try #require(try bridge.resolve(prompt, response: answer))
            #expect(call.method == "exec.approval.resolve")
            #expect(call.params == ["id": .string("remote"), "decision": .string(decision)])
            let duplicate = try bridge.resolve(prompt, response: answer)
            #expect(duplicate == nil)
        }
    }

    @Test func neverWidensAuthorityOrAnswersOnHandlerFailure() throws {
        let bridge = OpenClawPrompts()
        for (choice, all) in [("always", true), ("session", false), ("once", true)] {
            let prompt = try request(bridge, "exec.approval.requested", exec)
            #expect(throws: DirectHermesError.self) {
                _ = try bridge.resolve(prompt, response: .result(.object(["choice": .string(choice), "all": .boolean(all)])))
            }
        }
        let prompt = try request(bridge, "exec.approval.requested", exec)
        let result = try bridge.resolve(prompt, response: .error(code: -32601, message: "Unsupported"))
        #expect(result == nil)
        var row = exec
        row["canDecide"] = .boolean(false)
        #expect(receive(bridge, "exec.approval.requested", row).isEmpty)
        row = exec
        row["request"] = .object(["command": .string("run"), "sessionKey": .string(key),
                                  "allowedDecisions": .array([.string("deny")])])
        let restricted = try request(bridge, "exec.approval.requested", row)
        #expect(restricted.params["choices"] == .array([.string("deny")]))
        #expect(throws: DirectHermesError.self) {
            _ = try bridge.resolve(restricted, response: .result(.object(["choice": .string("once"), "all": .boolean(false)])))
        }
    }

    @Test func questionMapsLabelsToValuesAndDistinguishesExplicitCancel() throws {
        let bridge = OpenClawPrompts()
        let prompt = try request(bridge, "question.requested", question([city]))
        #expect(prompt.method == "clarify")
        #expect(prompt.params["choices"] == .array([.string("Rome"), .string("Paris")]))
        let call = try #require(try bridge.resolve(prompt, response: .result(.object(["answer": .string("Rome")]))))
        #expect(call.method == "question.resolve")
        #expect(call.params == ["id": .string("remote"),
                                "answers": .object(["answers": .object(["city": .array([.string("roma")])])])])
        let replacement = try request(bridge, "question.requested", question([city]))
        #expect(prompt.id != replacement.id)
        let cancelled = try #require(try bridge.resolve(replacement, response: .result(.object([:]))))
        #expect(cancelled.params == ["id": .string("remote"), "cancel": .boolean(true)])
        let restricted = try request(bridge, "question.requested", question([city]))
        #expect(throws: DirectHermesError.self) {
            _ = try bridge.resolve(restricted, response: .result(.object(["answer": .string("Denver")])))
        }
    }

    @Test func directPromptStoreOffersOnlyAllowedAnswersAndKeepsHermesDefaults() async throws {
        let bridge = OpenClawPrompts()
        let identity = NSObject()
        let connection = DirectHermesPromptConnection(
            owner: UUID(), principalIdentity: "host", clientIdentity: ObjectIdentifier(identity),
            transportGeneration: .init(UUID())
        )
        let store = DirectHermesPromptStore()
        store.beginConnection(connection)
        defer { store.retireConnection(connection) }
        try store.bind(profile: "main", runtimeID: runtime, visibleSessionID: "chat", connection: connection)
        try store.setContract(.serverRequests, legacy: [], hostIdentity: "host", profile: "main",
                              runtimeID: runtime, visibleSessionID: "chat")
        let prompt = try request(bridge, "question.requested", question([city]))
        let task = Task { await store.handle(prompt, connection: connection) }
        for _ in 0..<100 where store.waitingPrompts().isEmpty { await Task.yield() }
        let card = try #require(store.waitingPrompts().first)
        let displayed = try #require(card.clarification?.questions.first)
        #expect(card.title == "Question")
        #expect(!displayed.answerShape.allowsCustomResponse)
        #expect(store.dashboardClarifications().first?.questions.first?.allowsCustomResponse == false)
        #expect(throws: DirectHermesWorkspaceError.self) { try store.answerClarification(card, answer: "Other") }
        try store.answerClarification(card, answer: "Rome")
        let result = await task.value
        let call = try #require(try bridge.resolve(prompt, response: result))
        #expect(call.params["answers"]?.object?["answers"]?.object?["city"] == .array([.string("roma")]))

        let legacy = try DirectHermesPrompt.legacy(
            eventType: "clarify.request", payload: [
                "request_id": .string("hermes"), "question": .string("City?"), "choices": .array([.string("Rome")]),
            ], hostIdentity: "host", profile: "main", runtimeSessionID: runtime, visibleSessionID: "chat"
        )
        let stock = try #require(legacy.clarification?.questions.first)
        #expect(legacy.title == "Hermes has a question")
        #expect(stock.answerShape.allowsCustomResponse)
        #expect(try DirectHermesPromptStore.validatedAnswer("Other", for: stock) == "Other")
    }

    @Test func preservesBatchAndMultiSelectAnswers() throws {
        let bridge = OpenClawPrompts()
        var cities = city
        cities["multiSelect"] = .boolean(true)
        let date: Object = ["questionId": .string("date"), "question": .string("When?"), "options": .array([])]
        let prompt = try request(bridge, "question.requested", question([cities, date]))
        #expect(prompt.params["questions"]?.array?.count == 2)
        let values: Object = ["city": .string(#"["Paris","Rome"]"#), "date": .string("June")]
        let call = try #require(try bridge.resolve(prompt, response: .result(.object(["answers": .object(values)]))))
        let answers = try #require(call.params["answers"]?.object?["answers"]?.object)
        #expect(answers["city"] == .array([.string("Paris"), .string("roma")]))
        #expect(answers["date"] == .array([.string("June")]))
    }

    @Test func declinesSecretsSpecialInputsMalformedAndUnattachedRequests() {
        let bridge = OpenClawPrompts()
        for field in ["isSecret", "secretStore", "secretStoreExisting", "desktop", "resource", "url"] {
            var blocked = city
            blocked[field] = .boolean(true)
            #expect(receive(bridge, "question.requested", question([blocked])).isEmpty)
        }
        #expect(receive(bridge, "question.requested", question([city, city])).isEmpty)
        var fields = question([city])
        fields["sessionKey"] = .string("agent:other")
        #expect(receive(bridge, "question.requested", fields).isEmpty)
        var stale = exec
        stale["expiresAtMs"] = .integer(100)
        #expect(receive(bridge, "exec.approval.requested", stale).isEmpty)
        #expect(receive(bridge, "plugin.approval.requested", exec).isEmpty)
        #expect(bridge.openRequests(runtime).isEmpty)
    }

    @Test func remoteResolutionCancelsOnlyItsOwnRequest() throws {
        let bridge = OpenClawPrompts()
        let ask = try request(bridge, "question.requested", question([city]))
        let approve = try request(bridge, "exec.approval.requested", exec)
        #expect(receive(bridge, "question.requested", question([city])).isEmpty)
        let messages = receive(bridge, "question.resolved", ["id": .string("remote")])
        guard case .event(let event) = messages.first else { throw DirectHermesError.invalidResponse }
        let cancellation = try DirectHermesWire.cancellation(in: event)
        #expect(cancellation.method == ask.method && cancellation.id == ask.id)
        let stale = try bridge.resolve(ask, response: .result(.object([:])))
        #expect(stale == nil)
        #expect(bridge.openRequests(runtime).first?.object?["id"] == .string(approve.id))
    }

    @Test func reconnectFiltersOperatorWideResultsAndDeduplicatesLiveEvents() async throws {
        let bridge = OpenClawPrompts()
        let approval = try request(bridge, "exec.approval.requested", exec)
        var other = question([city])
        other["sessionKey"] = .string("agent:other")
        other["id"] = .string("other")
        await bridge.pending(key, sessionID: runtime) { method, params in
            #expect(params.isEmpty)
            if method == "question.list" { return .object(["questions": .array([.object(other), .object(question([city]))])]) }
            if ["plugin.approval.list", "openclaw.approval.list"].contains(method) { return .array([]) }
            #expect(method == "exec.approval.list")
            return .array([.object(exec)])
        }
        let rows = bridge.openRequests(runtime)
        #expect(rows.count == 2)
        #expect(rows.contains { $0.object?["id"] == .string(approval.id) })
        #expect(rows.allSatisfy { $0.object?["params"]?.object?["session_id"] == .string(runtime) })
        #expect(bridge.openRequests("other-runtime").isEmpty)
        #expect(receive(bridge, "question.requested", question([city])).isEmpty)
    }

    @Test func remoteResolutionWinsOverAnInflightList() async {
        let bridge = OpenClawPrompts()
        var attempts = 0
        await bridge.pending(key, sessionID: runtime) { method, _ in
            guard method == "question.list" else { throw DirectHermesError.invalidResponse }
            attempts += 1
            if attempts == 1 {
                _ = receive(bridge, "question.resolved", ["id": .string("remote")])
                return .object(["questions": .array([.object(question([city]))])])
            }
            return .object(["questions": .array([])])
        }
        #expect(attempts == 2)
        #expect(bridge.openRequests(runtime).isEmpty)
    }
}

extension OpenClawPromptTests {
    @Test func pluginApprovalsStayBoundToTheSpecificSessionAndPlugin() throws {
        let bridge = OpenClawPrompts()
        var source: Object = ["sessionKey": .string(key), "pluginId": .string("reports"),
            "title": .string("Publish report"), "description": .string("Share with the team"),
            "allowedDecisions": .array([.string("allow-once"), .string("deny")])]
        var row: Object = ["id": .string("plugin:local"), "approvalKind": .string("plugin"), "expiresAtMs": expires]
        let event = "plugin.approval.requested"
        for field in ["sessionId", "agentId", "scope", "hasReviewEvidence"] {
            source[field] = field == "hasReviewEvidence" ? .boolean(true) : .string("other")
            row["request"] = .object(source)
            #expect(receive(bridge, event, row).isEmpty)
            source[field] = nil
        }
        source["sessionId"] = .string(runtime)
        row["request"] = .object(source)
        let prompt = try request(bridge, event, row)
        #expect(prompt.params["tool_name"] == .string("plugin"))
        #expect(prompt.params["description"]?.string?.contains("reports") == true)
        let answer = DirectHermesServerResponse.result(.object(["choice": .string("deny"), "all": .boolean(false)]))
        let response = try #require(try bridge.resolve(prompt, response: answer))
        #expect(response.method == "plugin.approval.resolve")
        #expect(response.physicalID == runtime)
        #expect(response.params == ["decision": .string("deny"), "id": .string("plugin:local")])
    }

    @Test func staleQuestionsAreIgnoredAndChildRepliesRetainTheirOrigin() throws {
        let bridge = OpenClawPrompts()
        var row = question([city])
        row["sessionId"] = .string("replaced")
        #expect(receive(bridge, "question.requested", row).isEmpty)
        row["sessionId"] = .string("child")
        let result = bridge.receive("question.requested", payload: row, presenting: { _ in self.runtime }) { _ in "child" }
        guard case .request(let ask) = result.first else { throw DirectHermesError.invalidResponse }
        #expect(ask.sessionID == runtime)
        let answer = try #require(try bridge.resolve(ask, response: .result(.object(["answer": .string("Rome")]))))
        #expect(answer.physicalID == "child")
    }
}

extension OpenClawPromptTests {
    @Test func secretIsPrivateToOneFieldAndPreservesWhitespaceAndHosts() throws {
        let bridge = OpenClawPrompts()
        let hosts: JSON = .array([.string("api.example.com")])
        let secret: Object = ["questionId": .string("credential"), "question": .string("Provide a token"),
            "isSecret": .boolean(true), "options": .array([]),
            "secretStore": .object(["name": .string("SERVICE_TOKEN"), "kind": .string("secret"), "allowedHosts": hosts])]
        // Over unencrypted HTTP the card can only skip (OpenClawRecordedPromptTests has the whole card).
        let locked = try request(bridge, "question.requested", question([secret]))
        #expect(locked.params["choices"] == .array([.string("Skip")]) && locked.params["gateway_input"] == nil)
        _ = receive(bridge, "question.resolved", ["id": .string("remote")])
        bridge.secureTransport = true
        let ask = try request(bridge, "question.requested", question([secret, city]))
        let values: Object = ["credential": .string("  sample  "), "city": .string("Rome")]
        let call = try #require(try bridge.resolve(ask, response: .result(.object(["answers": .object(values)]))))
        let answers = try #require(call.params["answers"]?.object?["answers"]?.object)
        #expect(answers["credential"] == .array([.string("  sample  ")]))
        #expect(answers["city"] == .array([.string("roma")]))
        #expect(call.params["secretStoreAllowedHosts"] == hosts)
    }

    @Test func scopedDecisionsRequireTheExactRequestedEvidence() async throws {
        let bridge = OpenClawPrompts()
        var event = exec
        var row = try #require(event["request"]?.object)
        row["hasReviewEvidence"] = .boolean(true)
        row["scope"] = .object(["kind": .string("external-post"), "visibility": .string("public"),
                               "target": .string("News")])
        event["request"] = .object(row)
        #expect(receive(bridge, "exec.approval.requested", event).isEmpty)
        let evidence = await bridge.review(event) { name, params in
            #expect(name == "approval.get")
            #expect(params["includeReviewEvidence"] == .boolean(true))
            return .object(["approval": .object(["id": .string("remote"), "expiresAtMs": event["expiresAtMs"]!,
                "status": .string("pending"), "presentation": .object(["kind": .string("exec")])]),
                "reviewEvidence": .string("Content preview")])
        }
        let result = bridge.receive("exec.approval.requested", payload: event, evidence: evidence) { _ in runtime }
        guard case .request(let review) = result.first else { throw DirectHermesError.invalidResponse }
        let detail = try #require(review.params["description"]?.string)
        #expect(detail.contains("Content preview"))
        #expect(detail.contains("public"))
    }
}

extension OpenClawPromptTests {
    @Test func desktopAndResourceQuestionsRoundTripAlongsideIndependentTextFields() throws {
        let bridge = OpenClawPrompts()
        let field: Object = ["questionId": .string("desk"), "question": .string("Review"),
                             "options": .array([]), "desktop": .object(["source": .object(["kind": .string("host")])])]
        let resource: Object = ["questionId": .string("files"), "question": .string("Select files"),
            "multiSelect": .boolean(true), "options": .array([]), "resource": .object([
                "selection": .string("explicit"), "userOptions": .object(["kind": .string("file")])])]
        let ask = try request(bridge, "question.requested", question([field, resource]))
        let rows = try #require(ask.params["questions"]?.array)
        let metadata = try #require(rows[0].object?["gateway_input"]?.object)
        let remote = try #require(metadata["requestId"]?.string)
        #expect(metadata["sessionId"] == .string(runtime))
        #expect(metadata["localId"] == .string(ask.id))
        #expect(bridge.isPending(id: remote, sessionID: runtime, localID: ask.id))
        #expect(rows[1].object?["gateway_input"]?.object?["resource"] == resource["resource"])
        let response: Object = ["desk": .string("Done"), "files": .string(#"["file:a","file:b"]"#)]
        let answer = try #require(try bridge.resolve(ask, response: .result(.object(["answers": .object(response)]))))
        #expect(answer.params["answers"]?.object?["answers"]?.object?["files"] == .array([.string("file:a"), .string("file:b")]))
        let replacement = try request(bridge, "question.requested", question([field]))
        #expect(!bridge.isPending(id: remote, sessionID: runtime, localID: ask.id))
        #expect(bridge.isPending(id: remote, sessionID: runtime, localID: replacement.id))
        let shape = ClarificationAnswers.Question(choices: [], isMultiSelect: false, lockedAnswer: nil,
                                                  allowsCustomResponse: true, gatewayInput: [:])
        #expect(ClarificationAnswers.answers(for: [shape, shape], selections: [:], ownWords: "unrelated") == nil)
        #expect(ClarificationAnswers.answers(for: [shape], selections: [:], ownWords: "", individual: [0: "  "]) == nil)
        var privateField = shape
        privateField.gatewayInput = ["isSecret": .boolean(true)]
        #expect(ClarificationAnswers.answers(for: [privateField], selections: [:], ownWords: "",
                                             individual: [0: "  example  "]) == ["  example  "])
        #expect(ClarificationAnswers.answers(for: [shape, shape], selections: [:], ownWords: "unrelated",
                                             individual: [0: "A", 1: "B"]) == ["A", "B"])
    }
}
