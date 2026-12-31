import AVFoundation

enum NeuReference {
    /// Decode and resample locally with the microphone's converter. Never call the host transcriber.
    static func read(_ data: Data, language: String) async throws -> ([Float], String) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".audio")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url, options: [.completeFileProtection, .atomic])
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard format.channelCount <= 2, (8000...192000).contains(format.sampleRate),
              (3...20).contains(Double(file.length) / format.sampleRate),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw NeuError.recording
        }
        let (stream, sink) = AsyncThrowingStream<[Float], Error>.makeStream(bufferingPolicy: .bufferingOldest(500))
        let converter = try VoiceTurnRecorder(inputFormat: format, local: sink)
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer)
            guard buffer.frameLength > 0, converter.append(buffer) else { throw NeuError.recording }
        }
        converter.discard()
        var audio = [Float]()
        let engine = try TinyRecognizer(asr: TinyPack.model(language).checkedFile(),
                                        vad: TinyPack.vad.checkedFile(), language: language)
        for try await packet in stream {
            try Task.checkCancellation()
            guard audio.count + packet.count <= 320000 else { throw NeuError.recording }
            audio += packet
            _ = try engine.push(packet)
        }
        return (audio, try engine.finish())
    }

    static func encode(_ runtime: any NeuRuntime, audio: [Float], transcript: String,
                       language: String, name: String, consent: Bool) async throws -> NeuVoice {
        guard consent, !transcript.isEmpty, !name.isEmpty, !transcript.contains("\0"),
              transcript.utf8.count <= 4096 else { throw NeuError.invalidVoice }
        try Task.checkCancellation()
        let words = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = try runtime.encode(audio, transcript: words, language: language)
        return try NeuVoice.custom(name: name, language: language, transcript: words,
                                   representation: data, consent: consent)
    }
}
