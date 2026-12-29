import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawSteeringTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    @MainActor
    private final class Fixture {
        let key = "agent:main:bighelp:chat"
        var calls: [(String, Object)] = []
        var lookupError: DirectHermesError?
        var deliveryError: DirectHermesError?
        var targetSession = "physical"
        var targetRun = "run"
        var active = true
        var receipt: JSON?
        var duringLookup: (() -> Void)?
        /// Runs the Gateway lists beside the reply's own.
        var alsoActive: [String] = []
        var duringDelivery: (() async -> Void)?

        func connect(strict: Bool = true, describe: Bool = true, write: Bool = true) throws -> OpenClawGateway {
            let gateway = OpenClawGateway(scope: "fixture") { [self] method, params in
                calls.append((method, params))
                switch method {
                case "sessions.steerTarget":
                    #expect(params == ["sessionKey": .string(key)])
                    if let lookupError { throw lookupError }
                    duringLookup?()
                    let target: JSON = active ? .object(["sessionId": .string(targetSession), "runId": .string(targetRun)]) : .null
                    return .object(["target": target])
                case "sessions.describe":
                    #expect(params == ["key": .string(key)])
                    duringLookup?()
                    return .object(["session": .object([
                        "key": .string(key), "sessionId": .string(targetSession), "hasActiveRun": .boolean(active),
                        "activeRunIds": .array(active ? (alsoActive + [targetRun]).map(JSON.string) : [])
                    ])])
                case "sessions.steerActive", "chat.send":
                    await duringDelivery?()
                    if let deliveryError { throw deliveryError }
                    // The Gateway names a sent message's run after its idempotency key, for a steer too.
                    if method == "chat.send" {
                        return receipt ?? .object(["runId": params["idempotencyKey"] ?? .null, "status": .string("started")])
                    }
                    return receipt ?? .object(["runId": .string(targetRun), "status": .string("accepted")])
                default: throw DirectHermesError.invalidResponse
                }
            }
            var methods = ["agents.list", "sessions.list", "chat.history", "chat.send"]
            if describe { methods.append("sessions.describe") }
            if strict { methods += ["sessions.steerTarget", "sessions.steerActive"] }
            let scopes = write ? ["operator.read", "operator.write"] : ["operator.read"]
            _ = try gateway.receive(.object([
                "type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
                "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                    "auth": .object(["role": .string("operator"), "scopes": .array(scopes.map(JSON.string))]),
                    "features": .object(["methods": .array(methods.map(JSON.string))])])]))
            let session = try gateway.remember(["sessionId": .string("physical"), "key": .string(key)], profile: "default")
            session.attached = true
            session.acceptedRun = "run"
            session.own("run")
            return gateway
        }

        var methods: [String] { calls.map { $0.0 } }

        func steer(_ gateway: OpenClawGateway, text: String = "Please revise") async throws -> String? {
            let result = try await gateway.rpc("session.steer", [
                "session_id": .string("physical"), "submission_id": .string("submission"), "text": .string(text)
            ])
            return result.object?["status"]?.string
        }
    }

    @Test func disabledOrUnidentifiedActiveOnlySteeringUsesOneVerifiedStandardSend() async throws {
        for reason in [
            "Active steering is disabled. Enable gateway.sessionControl.steeringEnabled explicitly.",
            "Active steering requires a current authenticated person with session write access."
        ] {
            let fixture = Fixture()
            fixture.lookupError = .rpcRejected(code: 4030, message: HermesRefusalMessage(reason))
            let gateway = try fixture.connect()
            #expect(try await fixture.steer(gateway) == "queued")
            #expect(fixture.methods == ["sessions.steerTarget", "sessions.describe", "chat.send"])
            #expect(fixture.calls.last?.1 == [
                "sessionKey": .string(fixture.key), "sessionId": .string("physical"),
                "expectedSessionId": .string("physical"), "queueMode": .string("steer"),
                "message": .string("Please revise"), "idempotencyKey": .string("submission")
            ])
        }
    }

    @Test func missingMethodsRequireAReadFenceAndWriteGrant() async throws {
        let fixture = Fixture()
        let standard = try fixture.connect(strict: false)
        #expect(standard.manifest.operationAvailability[.chatSteer] == .available)
        #expect(try await fixture.steer(standard) == "queued")
        #expect(fixture.methods == ["sessions.describe", "chat.send"])

        let unavailable = Fixture()
        let noLookup = try unavailable.connect(strict: false, describe: false)
        #expect(noLookup.manifest.operationAvailability[.chatSteer] != .available)
        #expect(try await unavailable.steer(noLookup) == "rejected")
        #expect(unavailable.calls.isEmpty)

        let reader = Fixture()
        let readOnly = try reader.connect(write: false)
        #expect(readOnly.manifest.operationAvailability[.chatSteer] != .available)
        await #expect(throws: DirectHermesError.rpcRejected(code: 4030)) { try await reader.steer(readOnly) }
        #expect(reader.calls.isEmpty)
    }

    @Test func strictSteeringTargetsOneRunAndPreservesLiteralText() async throws {
        let fixture = Fixture()
        let gateway = try fixture.connect(describe: false)
        #expect(try await fixture.steer(gateway, text: "/stop") == "queued")
        #expect(fixture.methods == ["sessions.steerTarget", "sessions.steerActive"])
        #expect(fixture.calls.last?.1 == [
            "sessionKey": .string(fixture.key), "sessionId": .string("physical"), "runId": .string("run"),
            "message": .string("/stop"), "idempotencyKey": .string("submission")
        ])
    }

    @Test func genericPermissionDenialAndLookupTimeoutDoNotSend() async throws {
        let errors: [DirectHermesError] = [
            .rpcRejected(code: 4030, message: HermesRefusalMessage("You cannot write to this session.")),
            .timedOut(outcomeUnknown: true)
        ]
        for error in errors {
            let fixture = Fixture()
            fixture.lookupError = error
            let gateway = try fixture.connect()
            #expect(try await fixture.steer(gateway) == "rejected")
            #expect(fixture.methods == ["sessions.steerTarget"])
        }
    }

    @Test func replacedIdleOrJustCompletedTargetsNeverReceiveTheDraft() async throws {
        for strict in [false, true] {
            for change in ["session", "run", "idle", "completed"] {
                let fixture = Fixture()
                let gateway = try fixture.connect(strict: strict)
                let session = try #require(gateway.sessions["physical"])
                switch change {
                case "session": fixture.targetSession = "replacement"
                case "run": fixture.targetRun = "next"
                case "idle": fixture.active = false
                default: fixture.duringLookup = { session.lastCompletedRun = "run" }
                }
                #expect(try await fixture.steer(gateway) == "rejected")
                #expect(fixture.methods == [strict ? "sessions.steerTarget" : "sessions.describe"])
            }
        }
    }

    @Test func standardSteeringDoesNotExecuteCommandsOrGuessBetweenRuns() async throws {
        let fixture = Fixture()
        let gateway = try fixture.connect(strict: false)
        for text in ["\n /stop", "  !echo hi", "  ", String(repeating: "x", count: 65_537)] {
            #expect(try await fixture.steer(gateway, text: text) == "rejected")
        }
        gateway.sessions["physical"]?.runs = ["run", "another"]
        #expect(try await fixture.steer(gateway) == "rejected")
        #expect(fixture.calls.isEmpty)
    }

    @Test func onlyMessagesSentFromHereMayWaitBesideTheReply() async throws {
        let stranger = Fixture()
        stranger.alsoActive = ["someone-else"]
        let refused = try stranger.connect(strict: false)
        #expect(try await stranger.steer(refused) == "rejected")
        #expect(stranger.methods == ["sessions.describe"])

        let fixture = Fixture()
        fixture.alsoActive = ["earlier-steer", "queued-message"]
        let gateway = try fixture.connect(strict: false)
        gateway.sessions["physical"]?.waiting = ["queued-message", "earlier-steer"]
        #expect(try await fixture.steer(gateway) == "queued")
        #expect(fixture.methods == ["sessions.describe", "chat.send"])
        #expect(gateway.sessions["physical"]?.waiting == ["queued-message", "earlier-steer", "submission"])
    }

    @Test func requestsThatOverlapGoOutOneAfterTheOther() async throws {
        let fixture = Fixture()
        let gateway = try fixture.connect(strict: false)
        var held: CheckedContinuation<Void, Never>?
        fixture.duringDelivery = {
            guard fixture.methods.filter({ $0 == "chat.send" }).count == 1 else { return }
            await withCheckedContinuation { held = $0 }
        }
        async let steered = fixture.steer(gateway)
        while held == nil { await Task.yield() }
        async let queued = gateway.rpc("prompt.submit", [
            "session_id": .string("physical"), "submission_id": .string("second"), "text": .string("Then this"),
            "queued": .boolean(true)
        ])
        for _ in 0..<64 { await Task.yield() }
        #expect(fixture.methods == ["sessions.describe", "chat.send"])
        held?.resume()
        #expect(try await steered == "queued")
        #expect(try await queued.object?["status"] == .string("queued"))
        #expect(fixture.methods == ["sessions.describe", "chat.send", "chat.send"])
        #expect(gateway.admitting.isEmpty)
    }

    /// The bare `final` of a steer's own run, as the Gateway sent it (`Fixtures/OpenClawSteering/steer-text.jsonl`).
    @Test func aSteerTheBotTakesBeforeTheReceiptIsNoTurnEither() async throws {
        let fixture = Fixture()
        let gateway = try fixture.connect(strict: false)
        let session = try #require(gateway.sessions["physical"])
        _ = try gateway.receive(.object(["type": .string("event"), "event": .string("chat"), "payload": .object([
            "runId": .string("run"), "sessionKey": .string(fixture.key), "agentId": .string("main"), "seq": .integer(1),
            "state": .string("status"), "phase": .string("starting_model")])]))
        var early: [DirectHermesWire.Message] = []
        fixture.duringDelivery = {
            early = (try? gateway.receive(.object(["type": .string("event"), "event": .string("chat"), "payload": .object([
                "runId": .string("submission"), "sessionKey": .string(fixture.key), "seq": .integer(1),
                "state": .string("final")])]))) ?? []
        }
        #expect(try await fixture.steer(gateway) == "queued")
        #expect(early.isEmpty)
        for _ in 0..<200 where !session.checkingRuns.isEmpty { await Task.yield() }
        #expect(session.waiting.isEmpty)
        #expect(session.runs == ["run"])
    }

    @Test func aWaitingMessageTheGatewayNoLongerListsEndsItsTurn() async throws {
        let fixture = Fixture()
        let gateway = try fixture.connect(strict: false)
        gateway.announcedCheckInterval = .milliseconds(20)
        var published: [String] = []
        gateway.publish = { messages in
            for case .event(let event) in messages {
                published.append(event.type + (event.payload["running"]?.boolean.map { " running=\($0)" } ?? ""))
            }
        }
        let session = try #require(gateway.sessions["physical"])
        session.waiting = ["lost"]
        func chat(_ fields: Object) throws -> [String] {
            var payload: Object = ["runId": .string("run"), "sessionKey": .string(fixture.key), "agentId": .string("main")]
            payload.merge(fields) { $1 }
            return try gateway.receive(.object(["type": .string("event"), "event": .string("chat"), "payload": .object(payload)]))
                .compactMap { if case .event(let event) = $0 { event.type } else { nil } }
        }
        #expect(try chat(["state": .string("delta"), "deltaText": .string("Done")]) == ["message.start", "message.delta"])
        // The reply ends and the waiting message's turn begins at once, as Hermes starts a queued turn.
        #expect(try chat(["state": .string("final"), "message": .object(["content": .string("Done")])])
            == ["message.complete", "session.info", "message.start"])
        #expect(session.running)
        fixture.active = false
        for _ in 0..<200 where session.running { try await Task.sleep(for: .milliseconds(10)) }
        #expect(published == ["message.complete", "session.info running=false"])
        #expect(!session.running)
        #expect(session.waiting.isEmpty)
    }

    @Test func deliveryTimeoutAndUnknownReceiptsDoNotSwitchTransportsOrResend() async throws {
        for strict in [false, true] {
            let expected = strict ? ["sessions.steerTarget", "sessions.steerActive"] : ["sessions.describe", "chat.send"]
            let fixture = Fixture()
            fixture.deliveryError = .timedOut(outcomeUnknown: true)
            let gateway = try fixture.connect(strict: strict)
            await #expect(throws: DirectHermesError.timedOut(outcomeUnknown: true)) { try await fixture.steer(gateway) }
            #expect(fixture.methods == expected)

            let uncertain = Fixture()
            uncertain.receipt = .object(["status": .string("indeterminate"), "runId": .string("run")])
            let other = try uncertain.connect(strict: strict)
            await #expect(throws: DirectHermesError.disconnected(outcomeUnknown: true)) { try await uncertain.steer(other) }
            #expect(uncertain.methods == expected)
        }
    }

    @Test func strictRejectionOrConflictingReceiptNeverFallsThroughToChatSend() async throws {
        for state in ["rejected", "accepted", "in_flight"] {
            let fixture = Fixture()
            fixture.receipt = .object(["status": .string(state), "runId": .string("unrelated")])
            let gateway = try fixture.connect()
            if state == "rejected" {
                #expect(try await fixture.steer(gateway) == "rejected")
            } else {
                await #expect(throws: DirectHermesError.disconnected(outcomeUnknown: true)) { try await fixture.steer(gateway) }
            }
            #expect(fixture.methods == ["sessions.steerTarget", "sessions.steerActive"])
        }
    }

    @Test func rejectedGatewayRequestsNameTheConnectedRuntime() throws {
        let gateway = try Fixture().connect()
        let frames = try gateway.receive(.object([
            "type": .string("res"), "id": .string("probe"), "ok": .boolean(false),
            "error": .object(["code": .string("FORBIDDEN"), "message": .string("Write access required.")])
        ]))
        guard case .failure(_, let code, _, let message) = frames.first else {
            Issue.record("Missing refusal")
            return
        }
        #expect(code == 4030)
        #expect(message.sentence == "OpenClaw said: Write access required.")
        #expect(HermesRefusalMessage("Write access required.").sentence == "Hermes said: Write access required.")
    }
}

/// What a real OpenClaw 2026.12.22 Gateway answered and broadcast while Bighelp's requests ran against a
/// scripted model (`Fixtures/OpenClawSteering`, `OpenClawStop` and `OpenClawChat`: one JSON line per request,
/// answer and frame, in the order of the socket; other chats' frames are left out, and the machine's own path
/// is replaced). The fake Gateway only plays those lines back, so a Gateway request the recording doesn't have
/// next fails the test.
///
/// With `ordered: false` a request may come at any time, as one the adapter makes beside a turn does (a
/// title, the context meter): it gets the answer the Gateway gave to exactly that request, and one the
/// recording never held still fails the test. Long made-up text is short on disk: `⟦WORDS:0:6000⟧` is
/// `word00000 word00001 …` and `⟦REPEAT:40:lorem ⟧` one phrase forty times, as the scripted model wrote them.
@MainActor
final class OpenClawRecording {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    private let lines: [Object]
    private var cursor = 0
    private let ordered: Bool
    private var served = Set<Int>()
    /// A run the adapter names itself (a compaction's command) has another ID each time: recorded to played.
    private var renamed: [String: String] = [:]
    private var answering = false
    private let sessionID: String
    private let key: String
    private let title: String?
    /// How long after a reply the adapter reads the chat's context use; nil in the recordings made before it did.
    private let meter: Duration?
    private(set) var gateway: OpenClawGateway
    /// The chat as the app's own reducer builds it from the adapter's events.
    private(set) var projection: DirectHermesProjection
    /// The adapter's answer to each of the app's requests.
    private(set) var answers: [String] = []
    /// What the adapter threw for a request it refused.
    private(set) var errors: [any Error] = []
    /// The adapter's whole answer to each request it took.
    private(set) var results: [Object] = []
    private(set) var events: [String] = []
    /// Each `message.complete` the adapter sent, as the app got it.
    private(set) var completions: [Object] = []
    private(set) var turnsStarted = 0
    private(set) var turnsEnded = 0
    /// Each change of the chat's working state, as the app saw it.
    private(set) var working: [Bool] = []
    /// Every event the adapter sent that is no part of a reply's text, as the app got it.
    private(set) var notices: [(type: String, payload: Object)] = []

    init(_ name: String, folder: String = "OpenClawSteering", ordered: Bool = true, meter: Duration? = nil) throws {
        let url = URL(filePath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
            .appending(path: "Fixtures/\(folder)/\(name).jsonl")
        let lines = try Self.unpacked(String(contentsOf: url, encoding: .utf8)).split(separator: "\n").map {
            try JSONDecoder().decode(Object.self, from: Data($0.utf8))
        }
        let chat = try #require(lines.first { $0["session"] != nil }?["session"]?.object
            ?? lines.first { $0["call"] == .string("chat.send") }?["params"]?.object)
        key = try #require((chat["key"] ?? chat["sessionKey"])?.string)
        sessionID = try #require(chat["sessionId"]?.string)
        title = chat["title"]?.string
        self.ordered = ordered
        self.meter = meter
        self.lines = lines
        projection = DirectHermesProjection(conversationID: "chat", profile: "default", storedID: sessionID, epoch: "")
        gateway = OpenClawGateway(scope: "recording") { _, _ in throw DirectHermesError.notConnected }
        try connect().attached = true
    }

    /// A socket of its own adapter, with the chat in its list as `sessions.list` gives it.
    private func connect() throws -> OpenClawSession {
        gateway = OpenClawGateway(scope: "recording") { [unowned self] method, params in
            try self.answer(method, params)
        }
        // The newer recordings begin with what the Gateway granted their socket.
        let hello = lines.first { $0["hello"] != nil }?["hello"]?.object
        let methods = hello?["methods"] ?? .array(["agents.list", "sessions.list", "chat.history", "chat.send",
            "chat.abort", "sessions.describe", "sessions.steerTarget", "sessions.steerActive"].map(JSON.string))
        let scopes = hello?["scopes"] ?? .array(["operator.read", "operator.write", "operator.approvals",
                                                 "operator.questions"].map(JSON.string))
        _ = try gateway.receive(.object([
            "type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": scopes]),
                "features": .object(["methods": methods])])]))
        gateway.publish = { [unowned self] in self.take($0) }
        gateway.usageRefreshDelay = meter
        var row: Object = ["sessionId": .string(sessionID), "key": .string(key)]
        // A chat keeps the name it was made with on its row.
        row["displayName"] = title.map(JSON.string)
        return try gateway.remember(row, profile: "default")
    }

    static func unpacked(_ text: String) -> String {
        text.replacing(/⟦WORDS:(\d+):(\d+)⟧/) { match in
            let first = Int(match.1) ?? 0
            return (0..<(Int(match.2) ?? 0)).map { "word" + String(format: "%05d", first + $0) + " " }.joined()
        }.replacing(/⟦REPEAT:(\d+):([^⟧]*)⟧/) { String(repeating: String($0.2), count: Int($0.1) ?? 0) }
    }

    /// The session, as the adapter holds it.
    var session: OpenClawSession? { gateway.sessions[sessionID] }

    /// Waits for work the adapter does beside a request (a title, the context meter) to show.
    func settle(_ done: @MainActor () -> Bool) async {
        for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// The requests the recording holds that the adapter never made.
    var unasked: [String] {
        lines.indices.compactMap { served.contains($0) ? nil : lines[$0]["call"]?.string }
    }

    /// Plays the whole recording: the app's requests go to the adapter, the frames arrive in between.
    func play() async {
        while cursor < lines.count {
            let line = lines[cursor]
            cursor += 1
            if let frame = line["frame"]?.object {
                deliver(frame)
            } else if line["socket"] != nil {
                // The app was closed and opens the chat again: a new adapter, and nothing kept but the
                // counts. What the chat held before comes back from saved history, not from here.
                do { _ = try connect() } catch { Issue.record("No new socket: \(error)") }
                projection = DirectHermesProjection(conversationID: "chat", profile: "default", storedID: sessionID, epoch: "")
                events = []
                working = []
                turnsStarted = 0
                turnsEnded = 0
            } else if let step = line["step"]?.string {
                // A remote run has to pass its session check before the person can press Stop.
                if session?.checkingRuns.isEmpty == false { await settle { self.session?.checkingRuns.isEmpty == true } }
                var params: Object = ["session_id": .string(sessionID)]
                params["text"] = line["text"]
                params["submission_id"] = line["nonce"]
                // The app sends a command without an ID of its own; the recorded one keeps the playback exact.
                if step == "slash.exec" { params["command"] = params.removeValue(forKey: "text") }
                if step == "prompt.submit" { params["queued"] = .boolean(true) }
                params.merge(line["params"]?.object ?? [:]) { _, new in new }
                do {
                    let answer = try await request(step, params).object ?? [:]
                    answers.append(answer["status"]?.string ?? answer["output"]?.string ?? "no status")
                    results.append(answer)
                    // The app's client opens a running chat's turn from this snapshot.
                    if step == "session.activate" {
                        projection.seedSnapshot(answer, epoch: gateway.connectID)
                        if working.last != projection.running { working.append(projection.running) }
                    }
                } catch {
                    answers.append("\(error)")
                    errors.append(error)
                }
            } else if let method = line["call"]?.string, ordered {
                Issue.record("The adapter never asked the Gateway for \(method) (line \(cursor))")
            }
        }
    }

    /// One request of the app's. A compaction ends on a frame the Gateway sends after its last answer, so
    /// the frames next in the recording arrive while that request is under way, as they did.
    private func request(_ step: String, _ params: Object) async throws -> JSON {
        guard step == "session.compress", ordered else { return try await gateway.rpc(step, params) }
        answering = true
        let pending = Task {
            defer { answering = false }
            return try await gateway.rpc(step, params)
        }
        while answering {
            try? await Task.sleep(for: .milliseconds(2))
            while answering, cursor < lines.count, let frame = lines[cursor]["frame"]?.object {
                cursor += 1
                deliver(frame)
            }
        }
        return try await pending.value
    }

    private func answer(_ method: String, _ params: Object) throws -> JSON {
        guard ordered else { return try answerWhenever(method, params) }
        // The cross-device recording predates the run ownership check. Its opening
        // session row is the answer to that extra lookup, before the recorded abort.
        if method == "sessions.describe", params == ["key": .string(key)], session?.checkingRuns.isEmpty == false,
           cursor < lines.count, lines[cursor]["call"] == .string("chat.abort"), let row = lines.first?["session"] {
            return .object(["session": row])
        }
        // The Gateway goes on broadcasting while a request is on its way.
        while cursor < lines.count, let frame = lines[cursor]["frame"]?.object {
            cursor += 1
            deliver(frame)
        }
        guard cursor < lines.count, lines[cursor]["call"] == .string(method),
              matches(lines[cursor]["params"]?.object ?? [:], params) else {
            Issue.record("The recording has no \(method) with these parameters next (line \(cursor + 1))")
            throw DirectHermesError.invalidResponse
        }
        served.insert(cursor)
        cursor += 1
        while cursor < lines.count {
            let line = lines[cursor]
            cursor += 1
            if let frame = line["frame"]?.object {
                deliver(frame)
                continue
            }
            guard line["answer"] == .string(method) else { break }
            return try answered(line)
        }
        Issue.record("The recording has no answer to \(method)")
        throw DirectHermesError.invalidResponse
    }

    /// The Gateway's answer to exactly this request, wherever the recording holds it.
    private func answerWhenever(_ method: String, _ params: Object) throws -> JSON {
        let held = lines.indices.filter { lines[$0]["call"] == .string(method) && lines[$0]["params"] == .object(params) }
        // The same request twice is answered in the order the Gateway answered it, then as the last time.
        guard let index = held.first(where: { !served.contains($0) }) ?? held.last, index + 1 < lines.count,
              lines[index + 1]["answer"] == .string(method) else {
            Issue.record("The recording has no \(method) with these parameters: \(params)")
            throw DirectHermesError.invalidResponse
        }
        served.insert(index)
        return try answered(lines[index + 1])
    }

    private func answered(_ line: Object) throws -> JSON {
        if let result = line["result"] { return played(result) }
        // A refusal reaches the adapter as its own socket reader decodes it.
        let refusal = try gateway.receive(.object(["type": .string("res"), "id": .string("recorded"),
            "ok": .boolean(false), "error": line["error"] ?? .null]))
        guard case .failure(_, let code, _, let message) = refusal.first else { throw DirectHermesError.invalidResponse }
        throw DirectHermesError.rpcRejected(code: code, message: message)
    }

    /// The adapter's request is the recorded one, but for the ID of a run it names itself.
    private func matches(_ recorded: Object, _ asked: Object) -> Bool {
        if recorded == asked { return true }
        guard let then = recorded["idempotencyKey"]?.string, let now = asked["idempotencyKey"]?.string else { return false }
        var same = recorded
        same["idempotencyKey"] = .string(now)
        guard same == asked else { return false }
        renamed[then] = now
        return true
    }

    private func played(_ recorded: JSON) -> JSON {
        guard !renamed.isEmpty, let data = try? JSONEncoder().encode(recorded) else { return recorded }
        var text = String(decoding: data, as: UTF8.self)
        for (then, now) in renamed { text = text.replacingOccurrences(of: then, with: now) }
        return (try? JSONDecoder().decode(JSON.self, from: Data(text.utf8))) ?? recorded
    }

    private func deliver(_ recorded: Object) {
        var frame = played(.object(recorded)).object ?? recorded
        // The socket's own counter has gaps here, because other chats' frames are left out.
        frame["seq"] = nil
        do { take(try gateway.receive(.object(frame))) } catch { Issue.record("The adapter refused a frame: \(error)") }
    }

    private func take(_ messages: [DirectHermesWire.Message]) {
        for message in messages {
            // A notice that a list changed names no chat: the app reads the list again, not this chat.
            guard case .event(let event) = message, event.sessionID != "" else { continue }
            if event.type == "message.start" { turnsStarted += 1 }
            if event.type == "message.complete" { completions.append(event.payload) }
            if !event.type.hasPrefix("message.") { notices.append((event.type, event.payload)) }
            if projection.accept(event).terminal { turnsEnded += 1 }
            if event.type != "message.delta" || events.last != event.type { events.append(event.type) }
        }
        if !messages.isEmpty, working.last != projection.running { working.append(projection.running) }
    }

    /// The recorded frames, whole.
    var frames: [Object] { lines.compactMap { $0["frame"]?.object } }

    /// The run the Gateway gave each recorded send, in order.
    var runs: [String] {
        lines.compactMap { $0["answer"] == .string("chat.send") ? $0["result"]?.object?["runId"]?.string : nil }
    }

    /// The bot's messages in the chat, in order, each with how it stands.
    var replies: [String] {
        projection.items.compactMap { item in
            guard item.role == .assistant, case .message(let text) = item.content else { return nil }
            return "\(text) [\(item.metadata.delivery ?? "")\(item.metadata.endsTurn ? ", answer" : "")]"
        }
    }
}

/// Sending while an OpenClaw bot works, through everything the Gateway really sends back.
@MainActor
struct OpenClawBusySendTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    private func slow(_ words: Int) -> String { (0..<words).map { "slow\($0)" }.joined(separator: " ") }

    @Test func aSteerTheBotTakesStaysInItsTurn() async throws {
        let recording = try OpenClawRecording("steer-text")
        await recording.play()
        #expect(recording.answers == ["streaming", "queued"])
        #expect(recording.turnsStarted == 1)
        #expect(recording.turnsEnded == 1)
        #expect(recording.working == [true, false])
        #expect(recording.replies == ["\(slow(12)) [Received]", "STEERED_OK [Received, answer]"])
    }

    @Test func aSteerDuringAToolStaysInItsTurn() async throws {
        let recording = try OpenClawRecording("steer-tool")
        await recording.play()
        #expect(recording.answers == ["streaming", "queued"])
        #expect(recording.events == ["message.start", "tool.start", "tool.complete", "message.delta",
                                     "message.complete", "session.info"])
        #expect(recording.working == [true, false])
        #expect(recording.replies == ["STEERED_IN_TOOL [Received, answer]"])
        // The Gateway stops waiting for the tool so the bot can read the steer: that is no failure.
        #expect(recording.projection.activities.filter { $0.kind == .tool }.map(\.lifecycle) == [.cancelled])
    }

    @Test func severalSteersInOneTurnAreAllTaken() async throws {
        let recording = try OpenClawRecording("two-steers")
        await recording.play()
        #expect(recording.answers == ["streaming", "queued", "queued"])
        #expect(recording.turnsStarted == 1)
        #expect(recording.working == [true, false])
        #expect(recording.replies == ["\(slow(12)) [Received]", "STEER_ONE [Received, answer]"])
    }

    @Test func queuedMessagesAnswerOneByOneInFullWithoutAnIdleMoment() async throws {
        let recording = try OpenClawRecording("queue-queue")
        await recording.play()
        #expect(recording.answers == ["streaming", "queued", "queued"])
        #expect(recording.turnsStarted == 3)
        #expect(recording.turnsEnded == 3)
        #expect(recording.working == [true, false])
        #expect(recording.replies == ["\(slow(12)) [Received, answer]", "QUEUED_ONE [Received, answer]",
                                      "QUEUED_TWO [Received, answer]"])
    }

    @Test func aSteerBehindAQueuedMessageIsTaken() async throws {
        let recording = try OpenClawRecording("steer-after-queue")
        await recording.play()
        #expect(recording.answers == ["streaming", "queued", "queued"])
        #expect(recording.turnsStarted == 2)
        #expect(recording.working == [true, false])
        #expect(recording.replies == ["\(slow(12)) [Received]", "STEERED_AFTER_QUEUE [Received, answer]",
                                      "QUEUED_OK [Received, answer]"])
    }

    /// Hermes' Stop clears its queue and drops a steer nobody read yet; OpenClaw's stops one run and
    /// starts on the next waiting message at once.
    @Test func stopAlsoWithdrawsWhatWaitsBehindTheReply() async throws {
        let recording = try OpenClawRecording("stop-with-queue-and-steer")
        await recording.play()
        #expect(recording.answers == ["streaming", "queued", "queued", "interrupted"])
        #expect(recording.turnsStarted == 1)
        #expect(recording.working == [true, false])
        #expect(recording.replies == ["\(slow(4)) [Received, answer]"])
        #expect(recording.gateway.sessions.values.allSatisfy { !$0.running })
    }

    @Test func stopBetweenQueuedTurnsEndsTheWait() async throws {
        let recording = try OpenClawRecording("stop-between-queued-turns")
        await recording.play()
        #expect(recording.answers == ["streaming", "queued", "interrupted"])
        #expect(recording.turnsStarted == recording.turnsEnded)
        #expect(recording.working == [true, false])
        #expect(recording.replies == ["\(slow(12)) [Received, answer]"])
        #expect(recording.gateway.sessions.values.allSatisfy { !$0.running })
    }

    @Test func interruptAndSendDropsTheOldQueue() async throws {
        let recording = try OpenClawRecording("interrupt-and-send")
        await recording.play()
        #expect(recording.answers == ["streaming", "queued", "interrupted", "streaming"])
        #expect(recording.turnsStarted == 2)
        #expect(recording.replies.count == 2)
        #expect(recording.replies.last == "AFTER_INTERRUPT [Received, answer]")
    }

    /// The chat's frames are throttled: "Let me check" was all that streamed of the first message.
    @Test func whatTheBotSaysBeforeAToolIsAMessageOfItsOwn() async throws {
        let recording = try OpenClawRecording("talk-then-tool")
        await recording.play()
        #expect(recording.turnsStarted == 1)
        #expect(recording.replies == ["Let me check that for you. [Received]",
                                      "TALKTOOL_DONE after the tool. [Received, answer]"])
    }

    /// The model's last call said nothing new (OpenClaw asks it once more, and it answers NO_REPLY).
    /// Hermes then makes the message it already sent the turn's answer.
    @Test func aTurnThatEndsWithoutNewWordsKeepsItsLastMessageAsTheAnswer() async throws {
        let recording = try OpenClawRecording("talk-twice-then-silent")
        await recording.play()
        #expect(recording.turnsStarted == 1)
        #expect(recording.working == [true, false])
        #expect(recording.replies == ["First I look. [Received]", "Now I write. [Received, answer]"])
    }

    /// The Gateway runs a command at once, also one queued while the bot works: its answer comes under
    /// a run of its own in the middle of the reply. The app follows one turn at a time.
    @Test func aCommandsAnswerWaitsForTheReplyToEnd() async throws {
        let recording = try OpenClawRecording("command-while-busy")
        await recording.play()
        #expect(recording.answers == ["streaming", "queued"])
        #expect(recording.turnsStarted == 2)
        #expect(recording.turnsEnded == 2)
        #expect(recording.working == [true, false])
        #expect(recording.replies.count == 2)
        #expect(recording.replies.first == "\(slow(12)) [Received, answer]")
        #expect(recording.replies.last?.hasSuffix("Queue: steer [Received, answer]") == true)
        #expect(recording.gateway.sessions.values.allSatisfy { !$0.running && $0.waiting.isEmpty && $0.asides.isEmpty })
    }

    @Test func stopAfterASteerLandedKeepsBothParts() async throws {
        let recording = try OpenClawRecording("stop-after-steer-landed")
        await recording.play()
        #expect(recording.answers == ["streaming", "queued", "interrupted"])
        #expect(recording.turnsStarted == 1)
        #expect(recording.replies == ["\(slow(12)) [Received]", "\(slow(5)) [Received, answer]"])
    }
}
