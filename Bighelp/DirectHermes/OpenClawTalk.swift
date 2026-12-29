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
    private var events: [JSON] = []
    private var sequence = 0
    private var closed = false
    private var started = false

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
        default: return // Never dispatch a tool from a caption or a transport event.
        }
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

    /// A live call stays on the transport where it started. A Gemini
    /// constrained websocket uses the companion's one-use token. OpenClaw's
    /// Google Duplex WebRTC ticket cannot authorize that websocket.
    func handlesTalk(_ operation: String, _ fields: Object, hasCompanion: Bool) async throws -> Bool {
        if operation == "native.voice.close" || operation == "native.voice.poll" {
            return talks[fields["voiceId"]?.string ?? ""] != nil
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

    private func talkAvailable(_ key: String, model: String) async throws -> Bool {
        // Asked without a model, the catalog answers for the Gateway's own
        // default and lists every model there is: a Gateway with only an API
        // key then looked ready for the subscription model, and the call failed.
        var params: Object = ["sessionKey": .string(key), "provider": .string("openai"), "model": .string(model)]
        var result: JSON?
        // The first read after a Gateway starts can answer that the catalog is
        // warming (retryAfterMs 250) for up to its five-second refresh deadline.
        for attempt in 0..<24 where result == nil {
            do {
                result = try await call("talk.catalog", params)
            } catch DirectHermesError.rpcRejected(_, let message) where attempt < 23 &&
                message.text == "Talk catalog is warming; retry shortly" {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch DirectHermesError.rpcRejected(_, let message) where params.count == 3 &&
                message.text?.hasPrefix("invalid talk.catalog params") == true {
                // An older Gateway's catalog takes only the session.
                params = ["sessionKey": .string(key)]
            }
        }
        let providers = try OpenClawWorkspace.rows(result?.object?["realtime"]?.object?["providers"])
        return providers.contains { provider in
            provider["id"] == .string("openai") && provider["configured"] == .boolean(true) &&
                provider["models"]?.array?.contains(.string(model)) == true &&
                provider["transports"]?.array?.contains(.string("webrtc")) == true
        }
    }

    func closeTalk(_ voice: OpenClawTalk) async {
        if talks[voice.localID] === voice { talks[voice.localID] = nil }
        guard let id = voice.remoteID else { return }
        voice.remoteID = nil
        _ = try? await call("talk.client.close", ["voiceSessionId": .string(id), "sessionKey": .string(voice.session.key)])
    }

    func talk(_ op: String, _ fields: Object) async throws -> Object {
        let profile = try OpenClawWorkspace.required(fields["agentId"])
        let stored = try OpenClawWorkspace.required(fields["sessionId"])
        let local = fields["voiceId"]?.string ?? ""
        guard supportsTalk else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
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
            return ["enabled": .boolean(true), "available": .boolean(available), "interruptSupported": .boolean(false)]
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
            let response = try await call("talk.client.create", [
                "sessionKey": key, "model": .string(model), "provider": .string("openai"), "voice": .string(voice),
                "transport": .string("webrtc"), "brain": .string("agent-consult"), "mode": .string("realtime"),
                "capabilities": .array([.string("gateway-control-v1"), .string("voice-transcript")])
            ]).object
            guard let remote = response?["voiceSessionId"]?.string, !remote.isEmpty, remote.utf8.count <= 256,
                  !talks.values.contains(where: { $0.remoteID == remote }) else { throw WorkspaceClientError.invalidResponse }
            current.remoteID = remote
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
