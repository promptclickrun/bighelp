import Foundation

/// The Gateway owns the control channel, the agent's tools and transcript
/// persistence. The app exchanges audio SDP only and consumes talk.event.
@MainActor
final class OpenClawTalk {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]
    let session: OpenClawSession
    let localID: String
    var remoteID: String?
    /// The Gateway's ID of the call, kept once it closes: the lines it saved in the chat carry it.
    var savedID: String?
    var endedAt: Date?
    private var events: [JSON] = []
    private var sequence = 0
    private var closed = false
    private var started = false
    /// Work the call started in its chat and that still runs.
    private var consults = Set<String>()

    init(session: OpenClawSession, localID: String) {
        self.session = session
        self.localID = localID
    }

    func receive(_ payload: Object) {
        guard !closed, let remoteID, payload["voiceSessionId"] == .string(remoteID),
              let event = payload["talkEvent"]?.object, let type = event["type"]?.string else { return }
        var value: Object = [:]
        switch type {
        case "session.ready":
            guard !started else { return }
            started = true
            value["kind"] = .string("started")
        case "session.closed":
            closed = true
            value["kind"] = .string("closed")
        case "session.error":
            value = ["kind": .string("provider_error"), "fatal": .boolean(false)]
        case "transcript.delta", "transcript.done", "output.text.delta", "output.text.done":
            guard let text = event["payload"]?.object?["text"]?.string, !text.isEmpty,
                  text.utf8.count <= 32_768 else { return }
            value = ["kind": .string(type.hasSuffix(".done") ? "transcript_done" : "transcript_delta"),
                     "role": .string(type.hasPrefix("output.") ? "assistant" : "user"), "text": .string(text)]
        case "turn.cancelled":
            // The reply was cut off: what the screen showed of it is no longer being said.
            value["kind"] = .string("audio_cleared")
        default: return // Never dispatch a tool from a caption or a transport event.
        }
        post(value)
    }

    /// A chat event of the call's own chat. The Gateway runs what the voice model asks the bot for
    /// as a run there, under an ID it starts with "talk-"; the call screen shows that as working,
    /// where Hermes' call says so itself.
    func observe(_ payload: Object) {
        guard !closed, remoteID != nil, payload["sessionKey"] == .string(session.key),
              let run = payload["runId"]?.string, run.hasPrefix("talk-"), run.utf8.count <= 180,
              let state = payload["state"]?.string else { return }
        if ["final", "error", "aborted"].contains(state) {
            guard consults.remove(run) != nil else { return }
            post(["kind": .string("delegation_status"), "state": .string("result_sent"), "delegationId": .string(run)])
        } else if consults.count < 8, consults.insert(run).inserted {
            post(["kind": .string("delegation_status"), "state": .string("working"), "delegationId": .string(run)])
        }
    }

    private func post(_ value: Object) {
        sequence += 1
        events.append(.object(["sequence": .integer(sequence), "event": .object(value)]))
        if events.count > 128 { events.removeFirst() }
    }

    func poll(_ cursor: Int) throws -> Object {
        guard cursor >= sequence - events.count, cursor <= sequence else { throw WorkspaceClientError.conflict }
        let results = events.dropFirst(cursor - (sequence - events.count)).prefix(4)
        let next = cursor + results.count
        return ["voiceId": .string(localID), "next": .integer(next), "events": .array(Array(results)),
                "closed": .boolean(closed && next == sequence)]
    }
}

extension OpenClawGateway {
    var supportsTalk: Bool {
        // operator.write includes operator.talk on protocol 4.
        canSend &&
            methods.isSuperset(of: ["talk.catalog", "talk.client.create", "talk.client.close", "sessions.describe"])
    }

    /// What the Gateway does for a call itself, in the names the Hermes plugin lists its own features by.
    var voiceFeatures: Set<String> {
        supportsTalk ? ["native-voice-v1", LiveVoiceSpokenTurns.feature] : []
    }

    /// A live call stays on the transport where it started. A Gemini
    /// constrained websocket uses the companion's one-use token. OpenClaw's
    /// Google Duplex WebRTC ticket cannot authorize that websocket.
    func handlesTalk(_ operation: String, _ fields: Object, hasCompanion: Bool) async throws -> Bool {
        if operation == "native.voice.close" || operation == "native.voice.poll" {
            return talks[fields["voiceId"]?.string ?? ""] != nil
        }
        if operation == "native.voice.transcript" {
            let id = fields["voiceId"]?.string ?? ""
            return talks[id] != nil || pastTalks[id] != nil
        }
        guard supportsTalk, fields["provider"] != .string("gemini") else { return false }
        guard hasCompanion else { return true }
        let profile = try OpenClawWorkspace.required(fields["agentId"])
        let stored = try OpenClawWorkspace.required(fields["sessionId"])
        let session = try await resolve(id: stored, profile: profile)
        guard session.attached else { throw WorkspaceClientError.ownerChanged }
        let model = try Self.talkModel(fields)
        let available = try await talkAvailable(session.key, model: model)
        try Task.checkCancellation()
        guard sessions[stored] === session, session.attached else { throw WorkspaceClientError.ownerChanged }
        // A failed catalog read is not an invitation to start a paid call on
        // a different transport. Only an authoritative absence falls through.
        return available
    }

    private static func talkModel(_ fields: Object) throws -> String {
        switch fields["provider"]?.string {
        case "codex_subscription": return "gpt-live-1.1-codex"
        case "api_key": return "gpt-live-1"
        default: throw WorkspaceClientError.invalidRequest
        }
    }

    /// The first read after a Gateway starts, or after its config changed, can answer that the catalog
    /// is warming (retryAfterMs 250) for up to its five-second refresh deadline.
    func talkCatalog(_ params: Object) async throws -> JSON {
        for _ in 0..<23 {
            do {
                return try await call("talk.catalog", params)
            } catch DirectHermesError.rpcRejected(_, let message) where message.text == "Talk catalog is warming; retry shortly" {
                try await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        return try await call("talk.catalog", params)
    }

    private func talkAvailable(_ key: String, model: String) async throws -> Bool {
        // Asked without a model, the catalog answers for the Gateway's own
        // default and lists every model there is: a Gateway with only an API
        // key then looked ready for the subscription model, and the call failed.
        let result: JSON
        do {
            result = try await talkCatalog(["sessionKey": .string(key), "provider": .string("openai"), "model": .string(model)])
        } catch DirectHermesError.rpcRejected(_, let message) where
            message.text?.hasPrefix("invalid talk.catalog params") == true {
            // An older Gateway's catalog takes only the session.
            result = try await talkCatalog(["sessionKey": .string(key)])
        }
        let providers = try OpenClawWorkspace.rows(result.object?["realtime"]?.object?["providers"])
        return providers.contains { provider in
            provider["id"] == .string("openai") && provider["configured"] == .boolean(true) &&
                provider["models"]?.array?.contains(.string(model)) == true &&
                provider["transports"]?.array?.contains(.string("webrtc")) == true
        }
    }

    /// The Gateway saves a call's lines in its chat itself, as each one ends, and tells a client
    /// that hasn't subscribed nothing. The app's journal of spoken lines (Hermes' voice/transcript)
    /// is answered once the chat holds the newest line, so the chat on screen reads them then.
    private func spokenLines(_ voice: OpenClawTalk, _ fields: Object) async throws -> Object {
        guard let items = fields["items"]?.array, let newest = items.last?.object, items.count <= LiveVoiceSpokenTurns.maximumBatch,
              let role = newest["role"]?.string, let text = newest["text"]?.string, let call = voice.savedID else {
            throw WorkspaceClientError.invalidRequest
        }
        let history = try await self.call("chat.history", ["sessionKey": .string(voice.session.key), "limit": .integer(20)])
        let held = (history.object?["messages"]?.array ?? []).contains { item in
            guard let message = item.object, message["role"]?.string == role,
                  message["__openclaw"]?.object?["id"]?.string?.hasPrefix("voice:\(call):") == true else { return false }
            let line = Self.text(message["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
            // The journal keeps less of a very long line than the Gateway does.
            return line == text || (text.unicodeScalars.count >= LiveVoiceSpokenTurns.maximumTextLength && line.hasPrefix(text))
        }
        // Not there yet: the journal asks again in a second, as while a Hermes chat is busy. A line
        // still missing a while after the call is one the Gateway never saved; the chat reads what is.
        guard held || voice.endedAt.map({ Date().timeIntervalSince($0) > 10 }) == true else {
            throw WorkspaceClientError.rejected(code: "voice_chat_busy")
        }
        return ["voiceId": .string(voice.localID), "saved": .integer(0), "known": .integer(items.count)]
    }

    func closeTalk(_ voice: OpenClawTalk) async {
        if talks[voice.localID] === voice {
            talks[voice.localID] = nil
            // Its last lines can still be on their way into the chat.
            voice.endedAt = Date()
            pastTalks[voice.localID] = voice
            if pastTalks.count > 4, let oldest = pastTalks.values.min(by: { ($0.endedAt ?? .distantPast) < ($1.endedAt ?? .distantPast) }) {
                pastTalks[oldest.localID] = nil
            }
        }
        guard let id = voice.remoteID else { return }
        voice.remoteID = nil
        _ = try? await callThrough("talk.client.close", ["voiceSessionId": .string(id), "sessionKey": .string(voice.session.key)])
    }

    func talk(_ op: String, _ fields: Object) async throws -> Object {
        let profile = try OpenClawWorkspace.required(fields["agentId"])
        let stored = try OpenClawWorkspace.required(fields["sessionId"])
        let local = fields["voiceId"]?.string ?? ""
        guard supportsTalk else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        if op == "native.voice.transcript" {
            guard let voice = talks[local] ?? pastTalks[local], voice.session.profile == profile,
                  voice.session.id == stored else { throw WorkspaceClientError.ownerChanged }
            return try await spokenLines(voice, fields)
        }
        if op == "native.voice.poll" || op == "native.voice.close" {
            guard let voice = talks[local] else {
                if op == "native.voice.close" { return ["voiceId": .string(local)] }
                throw WorkspaceClientError.ownerChanged
            }
            guard voice.session.profile == profile, voice.session.id == stored else { throw WorkspaceClientError.ownerChanged }
            if op == "native.voice.close" {
                await closeTalk(voice)
                return ["voiceId": .string(local)]
            }
            guard sessions[stored] === voice.session, let cursor = fields["after"]?.integer else {
                throw WorkspaceClientError.ownerChanged
            }
            let result = try voice.poll(cursor)
            if result["closed"] == .boolean(true) { await closeTalk(voice) }
            return result
        }
        let session = try await resolve(id: stored, profile: profile)
        guard session.attached else { throw WorkspaceClientError.ownerChanged }
        try await refresh(session)
        let key = JSON.string(session.key)
        let model = try Self.talkModel(fields)
        if op == "native.voice.status" {
            let available = try await talkAvailable(session.key, model: model)
            var status: Object = ["enabled": .boolean(true), "available": .boolean(available),
                                  "interruptSupported": .boolean(false)]
            if !available {
                // The two GPT-Live choices need different sign-ins on the Gateway. Say which one
                // it could start, so the call screen can name the way out.
                let other = model == "gpt-live-1" ? "gpt-live-1.1-codex" : "gpt-live-1"
                let reason = (try? await talkAvailable(session.key, model: other)) != true ? "openclaw_not_set_up"
                    : other == "gpt-live-1" ? "openclaw_use_api_key" : "openclaw_use_subscription"
                status["reason"] = .string(reason)
            }
            return status
        }
        guard op == "native.voice.offer", !local.isEmpty, local.utf8.count <= 128,
              talks[local] == nil, talks.count < 2, let exchangeTalkOffer,
              let voice = fields["voice"]?.string, !voice.isEmpty, voice.utf8.count <= 80,
              let offer = fields["sdp"]?.string, !offer.isEmpty, offer.utf8.count <= 262144 else {
            throw WorkspaceClientError.invalidRequest
        }
        let current = OpenClawTalk(session: session, localID: local)
        talks[local] = current
        do {
            let response: Object?
            do {
                response = try await callThrough("talk.client.create", [
                    "sessionKey": key, "model": .string(model), "provider": .string("openai"), "voice": .string(voice),
                    "transport": .string("webrtc"), "brain": .string("agent-consult"), "mode": .string("realtime"),
                    "capabilities": .array([.string("gateway-control-v1"), .string("voice-transcript")])
                ]).object
            } catch DirectHermesError.rpcRejected(_, let message) {
                // The Gateway's own words stay off the call screen, which has words for these two reasons.
                let unset = message.text.map { $0.contains("is not configured") || $0.contains("No realtime voice provider") } == true
                throw WorkspaceClientError.rejected(code: unset ? "voice_provider_openclaw_not_set_up" : "voice_provider_refused")
            }
            guard let remote = response?["voiceSessionId"]?.string, !remote.isEmpty, remote.utf8.count <= 256,
                  !talks.values.contains(where: { $0.remoteID == remote }) else { throw WorkspaceClientError.invalidResponse }
            current.remoteID = remote
            current.savedID = remote
            guard response?["clientControl"]?.object?["owner"] == .string("gateway"),
                  response?["transport"] == .string("webrtc"), response?["provider"] == .string("openai"),
                  response?["model"] == .string(model),
                  response?["offerUrl"] == .string("/plugins/openai/realtime/calls"),
                  let ticket = response?["clientSecret"]?.string, (16...512).contains(ticket.utf8.count),
                  ticket.utf8.allSatisfy({ (33...126).contains($0) }) else { throw WorkspaceClientError.invalidResponse }
            try Task.checkCancellation()
            try await refresh(session)
            guard talks[local] === current, session.attached else { throw WorkspaceClientError.ownerChanged }
            let answer = try await exchangeTalkOffer(ticket, offer)
            try Task.checkCancellation()
            guard talks[local] === current, sessions[stored] === session, session.attached else {
                throw WorkspaceClientError.ownerChanged
            }
            return ["voiceId": .string(local), "sdp": .string(answer)]
        } catch {
            await closeTalk(current)
            throw error
        }
    }
}
