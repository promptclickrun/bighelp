import Foundation

extension OpenClawWorkspace {
    /// OpenClaw's configured speech provider is shared by the Gateway.
    /// tts.speak takes only the caller's text and returns a whole clip inline.
    /// Keep each reply on its initiating request, with no chat lookup, cached
    /// audio, global provider changes, or access to a path on the host.
    func speech(_ request: DirectHermesHTTPRequest) async throws -> JSON {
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
        let result = try await call("tts.speak", ["text": .string(text)])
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
