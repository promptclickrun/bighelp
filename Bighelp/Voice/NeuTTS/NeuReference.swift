import AVFoundation

enum NeuReference {
    /// Decode and resample locally with the microphone's converter. Never call the host transcriber.
    static func decode(_ recording: DirectHermesVoiceRecording) async throws -> [Float] {
        let ext: String
        switch recording.mimeType {
        case "audio/mp4", "audio/m4a", "audio/x-m4a": ext = "m4a"
        case "audio/wav", "audio/wave", "audio/x-wav": ext = "wav"
        case "audio/mpeg", "audio/mp3": ext = "mp3"
        case "audio/aac": ext = "aac"
        case "audio/flac": ext = "flac"
        default: throw NeuError.recording
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
        defer { try? FileManager.default.removeItem(at: url) }
        try recording.bytes.write(to: url, options: [.completeFileProtection, .atomic])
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
        for try await packet in stream {
            try Task.checkCancellation()
            guard audio.count + packet.count <= 320000 else { throw NeuError.recording }
            audio += packet
        }
        guard audio.count >= 48000 else { throw NeuError.recording }
        return audio
    }
}
