import Foundation
import Testing
@testable import Bighelp

/// A live call on an OpenClaw computer, as the call screen and the chat it opened in are told of it.
/// The Gateway's answers are recorded from OpenClaw 2026.12.22. No voice provider was reachable there,
/// so a call's own `talk.event` frames have the envelope recorded on the transcription relay, with
/// the types and payloads the Gateway's source gives a Gateway-controlled call.
@MainActor
struct OpenClawTalkTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    private static let key = "agent:main:bighelp:b7406894-e6d7-483b-9959-b343532695c0"
    private static let stored = "9d603b3e-5e88-4f75-9418-886231939c62"
    private static let remote = "44fb072c-0817-45d5-83f5-ceec71c42034"
    /// talk.client.create's answer for gpt-live-1, with the single-use broker token replaced.
    private static let created = #"{"provider":"openai","transport":"webrtc","clientSecret":"made-up-single-use-broker-token-0000000000","offerUrl":"/plugins/openai/realtime/calls","offerResponseMaxBytes":262144,"model":"gpt-live-1","voice":"marin","expiresAt":1798512708004,"voiceSessionId":"44fb072c-0817-45d5-83f5-ceec71c42034","clientControl":{"owner":"gateway"}}"#
    /// chat.history after the Gateway saved two lines of that call.
    private static let saved = #"{"sessionKey":"agent:main:bighelp:b7406894-e6d7-483b-9959-b343532695c0","sessionId":"9d603b3e-5e88-4f75-9418-886231939c62","messages":[{"role":"user","content":[{"type":"text","text":"What is on my list today?"}],"timestamp":1798512648050,"provenance":{"kind":"realtime_voice","sourceChannel":"talk"},"__openclaw":{"id":"voice:44fb072c-0817-45d5-83f5-ceec71c42034:line-1","recordTimestampMs":1798512648050,"transcriptPosition":{"source":"DVQqPkWOXMADaYeNpzm_Mo6khGNVEqLEOvxq5yzWOWs","rawSeq":1},"seq":1}},{"role":"assistant","content":[{"type":"text","text":"Two things: the report and the call at three."}],"api":"realtime","provider":"openai","model":"realtime-voice","stopReason":"stop","timestamp":1798512648149,"provenance":{"kind":"realtime_voice","sourceChannel":"talk"},"__openclaw":{"id":"voice:44fb072c-0817-45d5-83f5-ceec71c42034:line-2","recordTimestampMs":1798512648149,"transcriptPosition":{"source":"DVQqPkWOXMADaYeNpzm_Mo6khGNVEqLEOvxq5yzWOWs","rawSeq":2},"seq":2}}],"hasMore":false,"totalMessages":2}"#

    private static func decoded(_ text: String) throws -> JSON {
        try JSONDecoder().decode(JSON.self, from: Data(text.utf8))
    }

    /// One Gateway with one chat, and a call in it when `call()` has run.
    @MainActor
    private final class Computer {
        var history = #"{"sessionKey":"agent:main:bighelp:b7406894-e6d7-483b-9959-b343532695c0","sessionId":"9d603b3e-5e88-4f75-9418-886231939c62","messages":[],"hasMore":false,"totalMessages":0}"#
        var calls: [String] = []
        private(set) var gateway: OpenClawGateway!
        private var sequence = 0

        init(scopes: [String] = ["operator.read", "operator.write"]) throws {
            let row: Object = ["key": .string(OpenClawTalkTests.key), "sessionId": .string(OpenClawTalkTests.stored),
                               "agentId": .string("main")]
            let gateway = OpenClawGateway(scope: UUID().uuidString) { [unowned self] method, _ in
                self.calls.append(method)
                switch method {
                case "sessions.describe": return .object(["session": .object(row)])
                case "talk.client.create": return try OpenClawTalkTests.decoded(OpenClawTalkTests.created)
                case "talk.client.close": return .object(["ok": .boolean(true)])
                case "chat.history": return try OpenClawTalkTests.decoded(self.history)
                default: throw DirectHermesError.invalidResponse
                }
            }
            let methods = ["agents.list", "sessions.list", "sessions.describe", "chat.history", "chat.send",
                           "talk.catalog", "talk.client.create", "talk.client.close"]
            _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
                "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                    "auth": .object(["role": .string("operator"), "scopes": .array(scopes.map(JSON.string))]),
                    "features": .object(["methods": .array(methods.map(JSON.string))])])]))
            gateway.exchangeTalkOffer = { _, _ in "answer" }
            try gateway.remember(row, profile: "default").attached = true
            self.gateway = gateway
        }

        func fields(_ more: Object = [:]) -> Object {
            var fields: Object = ["agentId": .string("default"), "sessionId": .string(OpenClawTalkTests.stored),
                                  "voiceId": .string("local")]
            for (name, value) in more { fields[name] = value }
            return fields
        }

        func call() async throws {
            let answer = try await gateway.talk("native.voice.offer", fields([
                "voice": .string("marin"), "provider": .string("api_key"), "sdp": .string("audio")]))
            #expect(answer["sdp"] == .string("answer"))
        }

        /// A frame on the call's event channel, addressed as the Gateway addresses its owner.
        func hear(_ type: String, turn: String? = "turn-1", final: Bool? = nil, payload: JSON = .object([:])) throws {
            sequence += 1
            var event: Object = ["sessionId": .string(OpenClawTalkTests.remote), "mode": .string("realtime"),
                                 "transport": .string("webrtc"), "brain": .string("agent-consult"),
                                 "id": .string("\(OpenClawTalkTests.remote):\(sequence)"), "type": .string(type),
                                 "seq": .integer(sequence), "timestamp": .string("2026-12-29T01:59:42.807Z"), "payload": payload]
            event["turnId"] = turn.map(JSON.string)
            event["final"] = final.map(JSON.boolean)
            _ = try gateway.receive(.object(["type": .string("event"), "event": .string("talk.event"),
                "payload": .object(["voiceSessionId": .string(OpenClawTalkTests.remote), "talkEvent": .object(event)]),
                "recipientProfileId": .string("gateway-owner")]))
        }

        /// What the call screen is handed next (`native.voice.poll`).
        func events(after cursor: Int = 0) async throws -> [Object] {
            let page = try await gateway.talk("native.voice.poll", fields(["after": .integer(cursor)]))
            return (page["events"]?.array ?? []).compactMap { $0.object?["event"]?.object }
        }

        /// The journal's write for lines the call ended (`native.voice.transcript`).
        func save(_ lines: [(role: String, text: String)], voice: String = "local") async throws -> Object {
            try await gateway.talk("native.voice.transcript", fields([
                "voiceId": .string(voice),
                "items": .array(lines.enumerated().map { index, line in
                    .object(["id": .string("\(line.role.prefix(1))\(index + 1)"), "role": .string(line.role),
                             "text": .string(line.text), "interrupted": .boolean(false), "at": .number(1_798_512_648)])
                })]))
        }
    }

    // MARK: What was said shows in the chat

    @Test func aGatewayThatTakesCallsSaysItKeepsTheirLinesInTheChat() throws {
        #expect(try Computer().gateway.voiceFeatures == ["native-voice-v1", LiveVoiceSpokenTurns.feature])
        // A pairing that can't send can't call, and offers neither.
        #expect(try Computer(scopes: ["operator.read"]).gateway.voiceFeatures.isEmpty)
    }

    @Test func aCallsLinesAreAnsweredOnceTheGatewaysChatHoldsThem() async throws {
        let computer = try Computer()
        try await computer.call()
        try computer.hear("transcript.done", final: true,
                          payload: .object(["role": .string("user"), "text": .string("What is on my list today?")]))
        #expect(try await computer.events().first?["kind"] == .string("transcript_done"))

        // The Gateway saves each line itself. Until its chat has the line, the journal is told to ask again.
        let question = [(role: "user", text: "What is on my list today?")]
        await #expect(throws: WorkspaceClientError.rejected(code: "voice_chat_busy")) {
            try await computer.save(question)
        }
        computer.history = Self.saved
        let answer = try await computer.save(question)
        #expect(answer["voiceId"] == .string("local"))
        #expect(answer["known"] == .integer(1))
        // Nothing is written twice: the app only asked what the chat holds.
        #expect(Set(computer.calls) == ["sessions.describe", "talk.client.create", "chat.history"])

        // A line of the same words from someone else's mouth is not this one.
        await #expect(throws: WorkspaceClientError.rejected(code: "voice_chat_busy")) {
            try await computer.save([(role: "assistant", text: "What is on my list today?")])
        }
        // Lines still on their way when the call ends are answered too.
        _ = try await computer.gateway.talk("native.voice.close", computer.fields())
        #expect(computer.gateway.talks.isEmpty)
        let last = try await computer.save([(role: "assistant", text: "Two things: the report and the call at three.")])
        #expect(last["known"] == .integer(1))
    }

    @Test func theJournalOfSpokenLinesRereadsTheChatWhenTheGatewayHasSavedThem() async throws {
        let computer = try Computer()
        try await computer.call()
        // The app's own journal, sending as it sends to Hermes' voice/transcript.
        let journal = LiveVoiceSpokenTurns(retryWaits: [.milliseconds(20)])
        var rereads = 0
        journal.onSaved = { rereads += 1 }
        journal.send = { voice, lines in
            do {
                _ = try await computer.gateway.talk("native.voice.transcript", computer.fields([
                    "voiceId": .string(voice), "items": .array(lines)]))
                return .saved
            } catch WorkspaceClientError.rejected(let code, _) {
                return code == "voice_chat_busy" ? .wait : .refused
            } catch { return .wait }
        }
        journal.add(voiceID: "local", role: "user", text: "What is on my list today?")
        await journal.flush()
        #expect(rereads == 0)
        #expect(journal.pending.count == 1)

        computer.history = Self.saved
        for _ in 0..<200 where rereads == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(rereads == 1)
        #expect(journal.pending.isEmpty)
    }

    @Test func aCallTheGatewayDoesNotOwnKeepsItsLinesForWhoeverRunsIt() async throws {
        let computer = try Computer()
        try await computer.call()
        let mine = computer.fields(["items": .array([])])
        #expect(try await computer.gateway.handlesTalk("native.voice.transcript", mine, hasCompanion: true))
        // A Gemini call runs through Bighelp extras, which save its lines themselves or not at all.
        var other = mine
        other["voiceId"] = .string("gemini-call")
        #expect(try await computer.gateway.handlesTalk("native.voice.transcript", other, hasCompanion: true) == false)
        #expect(try await computer.gateway.handlesTalk("native.voice.transcript", other, hasCompanion: false) == false)
    }

    // MARK: What the call screen is told

    @Test func aCutOffReplyClearsItsCaption() async throws {
        let computer = try Computer()
        try await computer.call()
        try computer.hear("session.ready", turn: nil, payload: .object(["voiceSessionId": .string(Self.remote)]))
        try computer.hear("output.text.delta", payload: .object(["text": .string("Two things: the rep")]))
        // The person talks over the reply: the provider cancels its response and the Gateway ends the turn so.
        try computer.hear("turn.cancelled", final: true, payload: .object([:]))
        // A turn that simply ends says nothing more to the screen.
        try computer.hear("turn.ended", final: true, payload: .object([:]))
        let kinds = try await computer.events().compactMap { $0["kind"]?.string }
        #expect(kinds == ["started", "transcript_delta", "audio_cleared"])
    }

    @Test func workTheCallStartsInItsChatShowsAsWorkingUntilItEnds() async throws {
        let computer = try Computer()
        try await computer.call()
        // Recorded: a call's consult runs in the call's chat under a run ID the Gateway starts with "talk-".
        let run = "talk-5189cc11374a080edd1581e667d301701c1891d14e5e27bb0520e9b67a912df4"
        let frames = [
            #"{"type":"event","event":"chat","payload":{"runId":"\#(run)","sessionKey":"\#(Self.key)","agentId":"main","seq":1,"state":"status","phase":"preparing_workspace"},"recipientProfileId":"gateway-owner"}"#,
            #"{"type":"event","event":"chat","payload":{"runId":"\#(run)","sessionKey":"\#(Self.key)","agentId":"main","seq":6,"state":"delta","deltaText":"CONSU","message":{"role":"assistant","content":[{"type":"text","text":"CONSU"}],"timestamp":1798512656838}},"recipientProfileId":"gateway-owner"}"#,
            #"{"type":"event","event":"chat","payload":{"runId":"\#(run)","sessionKey":"\#(Self.key)","agentId":"main","seq":11,"state":"final","stopReason":"stop","message":{"role":"assistant","content":[{"type":"text","text":"CONSULT_OK"}],"timestamp":1798512656943,"openclawDisplayContent":[]}},"recipientProfileId":"gateway-owner"}"#,
        ]
        _ = try computer.gateway.receive(Self.decoded(frames[0]))
        _ = try computer.gateway.receive(Self.decoded(frames[1]))
        var events = try await computer.events()
        #expect(events == [["kind": .string("delegation_status"), "state": .string("working"), "delegationId": .string(run)]])
        _ = try computer.gateway.receive(Self.decoded(frames[2]))
        events = try await computer.events(after: 1)
        #expect(events == [["kind": .string("delegation_status"), "state": .string("result_sent"), "delegationId": .string(run)]])

        // A message the person types into the chat meanwhile is a turn of the chat, not work of the call.
        let typed = frames[0].replacingOccurrences(of: run, with: "0d1a65a2-6a2c-4b93-8a67-0c6a2f2a3a10")
        _ = try computer.gateway.receive(Self.decoded(typed))
        // Nor is another chat's work this call's.
        let elsewhere = frames[0].replacingOccurrences(of: Self.key, with: "agent:main:bighelp:another-chat")
        _ = try computer.gateway.receive(Self.decoded(elsewhere))
        #expect(try await computer.events(after: 2).isEmpty)
    }

    @Test func aCallEndedWhileItConnectsIsClosedOnTheGateway() async throws {
        // End cancels the task that offers the call, and the screen's own close then finds no call to close.
        for stage in ["talk.client.create", "the media exchange"] {
            let row: Object = ["key": .string(Self.key), "sessionId": .string(Self.stored), "agentId": .string("main")]
            var closed = [Object]()
            var offer: Task<Object, any Error>?
            let gateway = OpenClawGateway(scope: UUID().uuidString) { method, params in
                // As the real connection does: it sends nothing for a task that was cancelled.
                guard !Task.isCancelled else { throw DirectHermesError.cancelled(outcomeUnknown: false) }
                if method == stage { offer?.cancel() }
                if method == "talk.client.close" { closed.append(params) }
                guard !Task.isCancelled else { throw DirectHermesError.cancelled(outcomeUnknown: true) }
                switch method {
                case "sessions.describe": return .object(["session": .object(row)])
                case "talk.client.create": return try Self.decoded(Self.created)
                default: return .object(["ok": .boolean(true)])
                }
            }
            let methods = ["agents.list", "sessions.list", "sessions.describe", "chat.history", "chat.send",
                           "talk.catalog", "talk.client.create", "talk.client.close"]
            _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
                "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                    "auth": .object(["role": .string("operator"),
                                     "scopes": .array([.string("operator.read"), .string("operator.write")])]),
                    "features": .object(["methods": .array(methods.map(JSON.string))])])]))
            gateway.exchangeTalkOffer = { _, _ in
                offer?.cancel()
                try Task.checkCancellation()
                return "answer"
            }
            try gateway.remember(row, profile: "default").attached = true
            offer = Task {
                try await gateway.talk("native.voice.offer", ["agentId": .string("default"), "sessionId": .string(Self.stored),
                    "voiceId": .string("local"), "voice": .string("marin"), "provider": .string("api_key"),
                    "sdp": .string("audio")])
            }
            await #expect(throws: (any Error).self) { try await offer?.value }
            #expect(gateway.talks.isEmpty)
            #expect(closed == [["voiceSessionId": .string(Self.remote), "sessionKey": .string(Self.key)]], "ended during \(stage)")
        }
    }

    // MARK: Why a call can't start

    /// talk.catalog asked for one model, as recorded with only an OpenAI API key on the Gateway.
    private static func catalog(configured: Bool) throws -> JSON {
        try decoded(#"{"realtime":{"ready":\#(configured),"providers":[{"id":"openai","label":"OpenAI Realtime Voice","configured":\#(configured),"modes":["realtime"],"brains":["agent-consult"],"supportsBrowserSession":true,"defaultModel":"gpt-live-1","models":["gpt-realtime-2.1","gpt-realtime-2.1-mini","gpt-realtime-2","gpt-live-1","gpt-live-1.2","gpt-live-1-codex","gpt-live-1.1-codex"],"transports":["webrtc","gateway-relay"]}]}}"#)
    }

    @Test func aGatewayThatCanStartOnlyTheOtherGPTLiveChoiceSaysWhichOne() async throws {
        let row: Object = ["key": .string(Self.key), "sessionId": .string(Self.stored), "agentId": .string("main")]
        var ready: Set<String> = ["gpt-live-1"]
        let gateway = OpenClawGateway(scope: UUID().uuidString) { method, params in
            switch method {
            case "sessions.describe": return .object(["session": .object(row)])
            case "talk.catalog": return try Self.catalog(configured: ready.contains(params["model"]?.string ?? ""))
            default: throw DirectHermesError.invalidResponse
            }
        }
        let methods = ["agents.list", "sessions.list", "sessions.describe", "chat.history", "chat.send",
                       "talk.catalog", "talk.client.create", "talk.client.close"]
        _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"),
                                 "scopes": .array([.string("operator.read"), .string("operator.write")])]),
                "features": .object(["methods": .array(methods.map(JSON.string))])])]))
        try gateway.remember(row, profile: "default").attached = true
        func status(_ provider: String) async throws -> Object {
            try await gateway.talk("native.voice.status", ["agentId": .string("default"), "sessionId": .string(Self.stored),
                                                           "provider": .string(provider)])
        }
        // Only an API key: the subscription choice can't start, and the screen is told what could.
        var answer = try await status("codex_subscription")
        #expect(answer["available"] == .boolean(false))
        #expect(answer["reason"] == .string("openclaw_use_api_key"))
        answer = try await status("api_key")
        #expect(answer["available"] == .boolean(true))
        #expect(answer["reason"] == nil)
        // Only a ChatGPT sign-in.
        ready = ["gpt-live-1.1-codex"]
        #expect(try await status("api_key")["reason"] == .string("openclaw_use_subscription"))
        // Neither.
        ready = []
        #expect(try await status("api_key")["reason"] == .string("openclaw_not_set_up"))
        #expect(try await status("codex_subscription")["reason"] == .string("openclaw_not_set_up"))
    }

    @Test func aCallTheGatewayRefusesToStartSaysItIsNotSetUpThere() async throws {
        let row: Object = ["key": .string(Self.key), "sessionId": .string(Self.stored), "agentId": .string("main")]
        var closed = 0
        let gateway = OpenClawGateway(scope: UUID().uuidString) { method, _ in
            switch method {
            case "sessions.describe": return .object(["session": .object(row)])
            case "talk.client.create":
                // Recorded: UNAVAILABLE, as the adapter's codec hands a refusal on.
                throw DirectHermesError.rpcRejected(code: -32000, message: HermesRefusalMessage(
                    "Error: Realtime voice provider \"openai\" is not configured", openClaw: true))
            case "talk.client.close":
                closed += 1
                return .object(["ok": .boolean(true)])
            default: throw DirectHermesError.invalidResponse
            }
        }
        let methods = ["agents.list", "sessions.list", "sessions.describe", "chat.history", "chat.send",
                       "talk.catalog", "talk.client.create", "talk.client.close"]
        _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"),
                                 "scopes": .array([.string("operator.read"), .string("operator.write")])]),
                "features": .object(["methods": .array(methods.map(JSON.string))])])]))
        gateway.exchangeTalkOffer = { _, _ in "answer" }
        try gateway.remember(row, profile: "default").attached = true
        await #expect(throws: WorkspaceClientError.rejected(code: "voice_provider_openclaw_not_set_up")) {
            try await gateway.talk("native.voice.offer", ["agentId": .string("default"), "sessionId": .string(Self.stored),
                "voiceId": .string("local"), "voice": .string("cove"), "provider": .string("codex_subscription"),
                "sdp": .string("audio")])
        }
        #expect(gateway.talks.isEmpty)
        // No call was made, so there is none to close on the Gateway.
        #expect(closed == 0)
    }

    @Test func selectingVoiceChecksTheAccountAndCanEnableOnlyTheBlockedBundledProvider() async throws {
        var allow: [JSON] = [.string("bighelp"), .string("memory-core"), .string("skill-workshop")]
        var changed = false
        var writes: [Object] = []
        var calls: [String] = []
        let row: Object = ["key": .string(Self.key), "sessionId": .string(Self.stored), "agentId": .string("main")]
        let gateway = OpenClawGateway(scope: UUID().uuidString) { method, params in
            calls.append(method)
            switch method {
            case "agents.list":
                return .object(["defaultId": .string("main"), "agents": .array([.object(["id": .string("main")])])])
            case "sessions.describe": return .object(["session": .object(row)])
            case "talk.catalog":
                #expect(params["sessionKey"] == .string(Self.key))
                #expect(params["model"] == .string("gpt-live-1"))
                return changed ? try Self.catalog(configured: true)
                    : .object(["realtime": .object(["providers": .array([])])])
            case "plugins.list":
                return .object(["mutationAllowed": .boolean(true), "plugins": .array([.object(["id": .string("openai"),
                    "installed": .boolean(true), "enabled": .boolean(changed), "origin": .string("bundled")])])])
            case "config.get":
                return .object(["valid": .boolean(true), "hash": .string(changed ? "after" : "before"),
                    "sourceConfig": .object(["plugins": .object(["allow": .array(allow)]),
                        "talk": .object(["realtime": .object(["model": .string("a-different-default")])])])])
            case "config.patch":
                #expect(params["baseHash"] == .string("before"))
                let patch = try Self.decoded(try #require(params["raw"]?.string)).object ?? [:]
                writes.append(patch)
                try #require(patch.count == 1)
                allow = try #require(patch["plugins"]?.object?["allow"]?.array)
                changed = true
                return .object(["ok": .boolean(true)])
            case "talk.client.create":
                #expect(params["provider"] == .string("openai"))
                #expect(params["model"] == .string("gpt-live-1"))
                #expect(params["voice"] == .string("marin"))
                #expect(params["sessionKey"] == .string(Self.key))
                return try Self.decoded(Self.created)
            case "talk.client.close": return .object(["ok": .boolean(true)])
            default: throw DirectHermesError.invalidResponse
            }
        }
        let methods = ["agents.list", "sessions.list", "sessions.describe", "chat.history", "chat.send",
            "talk.catalog", "talk.client.create", "talk.client.close", "config.get", "config.patch", "plugins.list"]
        _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": .array(["operator.read", "operator.write", "operator.admin"].map(JSON.string))]),
                "features": .object(["methods": .array(methods.map(JSON.string))])])]))
        try gateway.remember(row, profile: "default").attached = true
        gateway.exchangeTalkOffer = { _, _ in "answer" }
        let service = OpenClawAdministration(gateway: gateway, profile: "default", isCurrent: { true })

        #expect(try await gateway.liveVoiceReadiness(profile: "default", provider: .apiKey) == .providerMissing)
        let plan = try #require(try await service.liveVoiceEnablePlan())
        #expect(writes.isEmpty) // Selecting, reading and showing the plan don't change the host.
        try await service.enableLiveVoice(plan) // Explicit in-app confirmation.
        #expect(writes == [["plugins": .object(["allow": .array([
            .string("bighelp"), .string("memory-core"), .string("skill-workshop"), .string("openai")])])]])
        #expect(try await gateway.liveVoiceReadiness(profile: "default", provider: .apiKey) == .ready)
        let offer = try await gateway.talk("native.voice.offer", [
            "agentId": .string("default"), "sessionId": .string(Self.stored),
            "provider": .string("api_key"), "voice": .string("marin"), "voiceId": .string("local"), "sdp": .string("audio")])
        #expect(offer["sdp"] == .string("answer"))
        #expect(!calls.contains("talk.config"))
        #expect(writes.count == 1)
        _ = try await gateway.talk("native.voice.close", ["voiceId": .string("local"),
            "agentId": .string("default"), "sessionId": .string(Self.stored)])
    }

    @Test func enablingVoiceNeverCreatesAnAllowlistOrOverridesADeny() {
        func plan(_ plugins: Object) -> OpenClawAdministration.LiveVoiceEnablePlan? {
            OpenClawAdministration.LiveVoiceEnablePlan.from(["valid": .boolean(true), "hash": .string("before"),
                "sourceConfig": .object(["plugins": .object(plugins)])])
        }
        #expect(plan([:]) == nil)
        #expect(plan(["allow": .array([])]) == nil)
        #expect(plan(["enabled": .boolean(false), "allow": .array([.string("bighelp")])]) == nil)
        #expect(plan(["allow": .array([.string("bighelp")]), "deny": .array([.string("openai")])]) == nil)
        #expect(plan(["allow": .array([.string("bighelp"), .string("openai")])]) == nil)
        let disabled = plan(["entries": .object(["openai": .object(["enabled": .boolean(false)])])])
        #expect(disabled?.allow == nil)
        #expect(disabled?.enableEntry == true)
    }

    @Test func coldSubscriptionCatalogRechecksExactModelAfterAccountStatusWithoutBillingFallback() async throws {
        var warmed = false
        var actualSubscription = true
        var accountReads = 0
        var catalogReads = 0
        let model = "gpt-live-1.1-codex"
        let key = "agent:main:main"
        let gateway = OpenClawGateway(scope: UUID().uuidString) { method, params in
            switch method {
            case "talk.catalog":
                catalogReads += 1
                #expect(params == ["sessionKey": .string(key), "provider": .string("openai"), "model": .string(model)])
                return .object(["realtime": .object(["providers": .array([.object([
                    "id": .string("openai"), "models": .array([.string(model)]),
                    "configured": .boolean(warmed),
                    "authRoute": .string(warmed && actualSubscription ? "chatgpt-sign-in" : "api-key"),
                    "transports": .array([.string("webrtc")])
                ])])])])
            case "models.authStatus":
                accountReads += 1
                #expect(params == ["agentId": .string("main")])
                warmed = true
                return .object(["providers": .array([.object(["provider": .string("openai"), "status": .string("ok")])])])
            default: throw DirectHermesError.invalidResponse
            }
        }
        let methods = ["agents.list", "sessions.list", "chat.history", "chat.send", "sessions.describe",
                       "talk.catalog", "talk.client.create", "talk.client.close", "models.authStatus"]
        _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": .array([.string("operator.read"), .string("operator.write")])]),
                "features": .object(["methods": .array(methods.map(JSON.string))])])]))
        #expect(try await gateway.liveReadiness(key, model: model) == .ready)
        #expect(accountReads == 1 && catalogReads == 2)
        // A connected text/API account does not license the subscription.
        warmed = false
        actualSubscription = false
        #expect(try await gateway.liveReadiness(key, model: model) == .accountNeeded)
        #expect(accountReads == 2 && catalogReads == 4)
    }

    @Test func subscriptionNeverFallsIntoTheAPIMediaCompanion() async throws {
        let computer = try Computer()
        #expect(try await computer.gateway.handlesTalk("native.voice.status", computer.fields([
            "provider": .string("codex_subscription")]), hasCompanion: true))
        // The optional companion cannot open subscription voice, so readiness
        // and errors must always come from the selected Gateway account.
        #expect(!computer.calls.contains("talk.catalog"))
    }

}
