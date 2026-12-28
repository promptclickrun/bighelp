import Foundation

extension OpenClawWorkspace {
    /// OpenClaw's configured speech provider is shared by the Gateway.
    /// tts.speak takes only the caller's text and returns a whole clip inline.
    /// Keep each reply on its initiating request, with no chat lookup, cached
    /// audio, global provider changes, or access to a path on the host.
    func speech(_ request: DirectHermesHTTPRequest, supportsTalkSpeech: Bool = false, supportsTTS: Bool = true) async throws -> JSON {
        guard request.method == .post, request.path == "/api/audio/speak",
              request.query.count == 1, request.query.first?.name == "profile",
              let profile = request.query.first?.value, !profile.isEmpty,
              request.body?.count == 1, let value = request.body?["text"]?.string,
              value.utf8.count <= 20_000, !value.contains("\0") else {
            throw WorkspaceClientError.invalidRequest
        }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw WorkspaceClientError.invalidRequest }
        try Task.checkCancellation()
        let agent = try await agentID(profile)
        try Task.checkCancellation()
        let choices = try await speechChoices(agent: agent)
        let overrides = try choices.value.fields()
        let useTalk = !overrides.isEmpty || !supportsTTS
        guard !useTalk || supportsTalkSpeech else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        try Task.checkCancellation()
        var payload = overrides
        payload["text"] = .string(text)
        // A synthesis request can be billable. Do not repeat it on another
        // provider after an error or discard a bot's voice selection.
        let result = try await call(useTalk ? "talk.speak" : "tts.speak", payload)
        try Task.checkCancellation()
        guard try await agentID(profile) == agent else { throw WorkspaceClientError.ownerChanged }

        // The Gateway socket has its own smaller message limit, even when
        // Bighelp grants the buffered speech endpoint a larger HTTP allowance.
        let limit = min(request.maximumResponseBytes, DirectHermesWire.maximumMessageBytes)
        guard let clip = result.object, let provider = clip["provider"]?.string,
              provider.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$", options: .regularExpression) != nil,
              let encoded = clip["audioBase64"]?.string, encoded.utf8.count <= limit,
              let bytes = Data(base64Encoded: encoded), let mime = Self.speechMIME(bytes) else {
            throw WorkspaceClientError.invalidResponse
        }
        if let reported = clip["mimeType"] {
            guard let type = reported.string?.lowercased(),
                  (["audio/mp3": "audio/mpeg", "audio/x-wav": "audio/wav", "audio/wave": "audio/wav"][type] ?? type) == mime
            else { throw WorkspaceClientError.invalidResponse }
        }
        return .object(["ok": .boolean(true), "provider": .string(provider), "mime_type": .string(mime),
                        "data_url": .string("data:\(mime);base64," + encoded)])
    }

    /// The MIME field is optional. Accept known container signatures only.
    /// AVAudioPlayer still validates the full clip before playing it.
    private static func speechMIME(_ data: Data) -> String? {
        guard data.count >= 12 else { return nil }
        if data.starts(with: "RIFF".utf8), data.dropFirst(8).starts(with: "WAVE".utf8) { return "audio/wav" }
        if data.starts(with: "ID3".utf8) { return "audio/mpeg" }
        if data[0] == 0xff, data[1] & 0xe0 == 0xe0 {
            return data[1] & 0x06 == 0 ? "audio/aac" : "audio/mpeg"
        }
        if data.starts(with: "fLaC".utf8) { return "audio/flac" }
        if data.starts(with: "OggS".utf8) { return "audio/ogg" }
        if data.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) { return "audio/webm" }
        if data.dropFirst(4).starts(with: "ftypM4A ".utf8) { return "audio/mp4" }
        return nil
    }
}


extension OpenClawWorkspace {
    struct SpeechOptions: Equatable {
        var voice = ""
        var model = ""
        var speed: Double?

        func fields() throws -> Object {
            var result: Object = [:]
            for (key, text) in [("voiceId", voice), ("modelId", model)] where !text.isEmpty {
                guard text.utf8.count <= 160, text == text.trimmingCharacters(in: .whitespacesAndNewlines),
                      text.rangeOfCharacter(from: .controlCharacters) == nil, !text.contains("://"),
                      HermesLogRedactor.redact(text) == text else { throw WorkspaceClientError.invalidRequest }
                result[key] = .string(text)
            }
            if let speed {
                guard speed.isFinite, (0.5...2.0).contains(speed) else { throw WorkspaceClientError.invalidRequest }
                result["speed"] = .number(speed)
            }
            return result
        }
    }

    struct SpeechChoices {
        let agent: String
        let value: SpeechOptions
        fileprivate let shared: SharedData?
        var onGateway: Bool { shared != nil }
    }

    private func speechKey(_ agent: String) -> String? {
        guard let scope, !scope.isEmpty else { return nil }
        return "bighelp.openclaw.speech." + Data(scope.utf8).base64EncodedString() + "." + agent
    }

    func speechChoices(agent: String) async throws -> SpeechChoices {
        let shared = try await sharedRead(agent, "voice")
        let raw: Object
        if let shared { raw = shared.value ?? [:] }
        else if let key = speechKey(agent), let data = UserDefaults.standard.data(forKey: key) {
            raw = try JSONDecoder().decode(Object.self, from: data)
        } else { raw = [:] }
        let selected = SpeechOptions(voice: raw["voiceId"]?.string ?? "", model: raw["modelId"]?.string ?? "",
                                     speed: raw["speed"]?.number)
        _ = try selected.fields()
        return SpeechChoices(agent: agent, value: selected, shared: shared)
    }

    func setSpeech(_ next: SpeechOptions, before: SpeechChoices,
                   current: @MainActor () -> Bool) async throws {
        let fields = try next.fields()
        try Task.checkCancellation()
        guard current() else { throw WorkspaceClientError.ownerChanged }
        if let shared = before.shared {
            var update = shared.value ?? [:]
            for key in ["voiceId", "modelId", "speed"] { update[key] = fields[key] }
            try await sharedSave(shared, update)
        } else {
            guard !sharedAvailable, let key = speechKey(before.agent),
                  try await speechChoices(agent: before.agent).value == before.value else { throw WorkspaceClientError.conflict }
            guard current() else { throw WorkspaceClientError.ownerChanged }
            if fields.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
            else { UserDefaults.standard.set(try JSONEncoder().encode(fields), forKey: key) }
        }
        guard current(), let verified = try? await speechChoices(agent: before.agent), verified.value == next else {
            throw WorkspaceClientError.outcomeUnknown
        }
    }
}
