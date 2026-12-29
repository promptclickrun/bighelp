import Foundation

/// One recording being turned into words by the Gateway's transcription
/// relay. Its words and its end come on talk.event, like a live call's.
@MainActor
final class OpenClawDictation {
    typealias Object = [String: BighelpJSONValue]
    var remoteID: String?
    private(set) var words: [String] = []
    private(set) var closed = false
    private(set) var failed = false
    private var waiter: CheckedContinuation<Void, Never>?

    func receive(_ payload: Object) {
        guard let remoteID, payload["transcriptionSessionId"] == .string(remoteID),
              let event = payload["talkEvent"]?.object, let type = event["type"]?.string else { return }
        switch type {
        case "transcript.done":
            guard let text = event["payload"]?.object?["text"]?.string?
                .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
                  words.reduce(text.utf8.count, { $0 + $1.utf8.count }) <= 1_024 * 1_024 else { return }
            words.append(text)
        case "session.error": failed = true
        case "session.closed":
            closed = true
            if event["payload"]?.object?["reason"] == .string("error") { failed = true }
            wake()
        default: return
        }
    }

    /// A file transcription is done when the close is answered. A streaming
    /// provider sends its last words after that; the Gateway gives it five seconds.
    func finish(within seconds: UInt64) async {
        guard !closed else { return }
        let deadline = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            self?.wake()
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { waiter = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in self?.wake() }
        }
        deadline.cancel()
    }

    private func wake() {
        waiter?.resume()
        waiter = nil
    }
}

extension OpenClawGateway {
    /// Hermes' /api/audio/transcribe for "Listens with: Computer". OpenClaw
    /// transcribes through a Talk session that takes telephone audio: create,
    /// append the recording, close, and read the words from talk.event. Which
    /// provider or local model listens is the Gateway's own configuration.
    func transcribe(_ request: DirectHermesHTTPRequest) async throws -> JSON {
        guard request.query.count == 1, request.query.first?.name == "profile",
              let profile = request.query.first?.value, !profile.isEmpty,
              let body = request.body, Set(body.keys).isSubset(of: ["data_url", "mime_type"]),
              let recording = body["data_url"]?.string else { throw WorkspaceClientError.invalidRequest }
        _ = try await workspace.agentID(profile)
        guard let audio = await Task.detached(priority: .userInitiated, operation: {
            Self.telephoneAudio(dataURL: recording)
        }).value else { throw WorkspaceClientError.invalidRequest }
        try Task.checkCancellation()

        let created: Object?
        do {
            created = try await callThrough("talk.session.create", [
                "mode": .string("transcription"), "transport": .string("gateway-relay"), "brain": .string("none")
            ]).object
        } catch DirectHermesError.rpcRejected(_, let message) {
            // No transcription provider has a key and no audio model is set up.
            throw WorkspaceClientError.rejected(code: "transcription_unavailable", message: message)
        }
        guard let id = created?["sessionId"]?.string, !id.isEmpty, id.utf8.count <= 256 else {
            throw WorkspaceClientError.invalidResponse
        }
        let dictation = OpenClawDictation()
        dictation.remoteID = id
        let local = UUID().uuidString
        dictations[local] = dictation
        defer { dictations[local] = nil }
        do {
            let format = created?["audio"]?.object
            guard created?["mode"] == .string("transcription"), format?["inputEncoding"] == .string("g711_ulaw"),
                  format?["inputSampleRateHz"] == .integer(8_000) else { throw WorkspaceClientError.invalidResponse }
            // The relay refuses a frame over 524,288 base64 characters. These are 30 seconds each.
            for start in stride(from: 0, to: audio.count, by: 240_000) {
                try Task.checkCancellation()
                let frame = audio[(audio.startIndex + start)..<(audio.startIndex + min(start + 240_000, audio.count))]
                _ = try await call("talk.session.appendAudio", [
                    "sessionId": .string(id), "audioBase64": .string(frame.base64EncodedString())
                ])
            }
            try Task.checkCancellation()
            _ = try await call("talk.session.close", ["sessionId": .string(id)])
        } catch {
            // Nobody waits for these words any more: have the provider drop them. The Gateway keeps a
            // session for half an hour and allows two on a connection. In a task of its own, because a
            // cancelled one sends nothing, and because the phone's own words don't wait for this.
            Task { _ = try? await call("talk.session.close", ["sessionId": .string(id), "discard": .boolean(true)]) }
            throw error
        }
        await dictation.finish(within: 8)
        try Task.checkCancellation()
        // Words that came before a failure can be part of a message, which must not go out as all of it.
        // The caller uses what the phone heard itself then.
        guard dictation.closed, !dictation.failed else {
            throw WorkspaceClientError.rejected(code: "transcription_failed")
        }
        var answer: Object = ["ok": .boolean(true), "transcript": .string(dictation.words.joined(separator: " "))]
        if let provider = created?["provider"]?.string, !provider.isEmpty, provider.utf8.count <= 128 {
            answer["provider"] = .string(provider)
        }
        return .object(answer)
    }

    /// The relay takes one kind of audio: G.711 µ-law at 8 kHz, one channel.
    /// The app records 16-bit PCM WAV at 16 kHz. Nil for anything but a 16-bit WAV.
    nonisolated static func telephoneAudio(dataURL: String) -> Data? {
        guard let comma = dataURL.firstIndex(of: ","), dataURL[..<comma].hasPrefix("data:audio/"),
              dataURL[..<comma].hasSuffix(";base64"),
              let recording = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])),
              recording.count <= DirectHermesVoiceRecording.maximumHostBytes else { return nil }
        let bytes = [UInt8](recording)
        guard bytes.count > 12, bytes[0..<4].elementsEqual("RIFF".utf8), bytes[8..<12].elementsEqual("WAVE".utf8),
              let (format, samples) = OpenClawWorkspace.SpeechParts.wav(bytes),
              Int(format[0]) | Int(format[1]) << 8 == 1, Int(format[14]) | Int(format[15]) << 8 == 16 else { return nil }
        let channels = Int(format[2]) | Int(format[3]) << 8
        let rate = (0..<4).reduce(0) { $0 | Int(format[4 + $1]) << (8 * $1) }
        let frames = samples.count / (2 * max(1, channels))
        guard (1...8).contains(channels), (8_000...192_000).contains(rate), frames > 0 else { return nil }
        let step = Double(rate) / 8_000
        var audio = Data(capacity: Int(Double(frames) / step) + 1)
        var index = 0
        while true {
            let from = Int(Double(index) * step)
            guard from < frames else { break }
            // Each telephone sample is the mean of the samples it covers, in every
            // channel: a plain low-pass before the rate drops.
            let to = min(frames, max(from + 1, Int(Double(index + 1) * step)))
            var sum = 0
            for position in (from * channels)..<(to * channels) {
                let at = samples.lowerBound + position * 2
                sum += Int(Int16(bitPattern: UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8))
            }
            audio.append(muLaw(sum / ((to - from) * channels)))
            index += 1
        }
        return audio
    }

    /// One 16-bit sample as G.711 µ-law.
    nonisolated static func muLaw(_ sample: Int) -> UInt8 {
        let sign = sample < 0 ? 0x80 : 0
        let level = min(abs(sample), 32_635) + 0x84
        var exponent = 7
        while exponent > 0, level & (0x80 << exponent) == 0 { exponent -= 1 }
        return UInt8(~(sign | exponent << 4 | (level >> (exponent + 3)) & 0x0f) & 0xff)
    }
}
