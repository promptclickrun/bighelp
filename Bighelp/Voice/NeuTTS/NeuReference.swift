import AVFoundation

enum NeuReference {
    static let maximumFileMiB = 512

    /// Decode and resample locally to 16 kHz mono. Never call the host transcriber.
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
        return try await decodeFile(url)
    }

    /// The recording controller checks file size and type before opening the stream.
    /// Limit by output frames, not container duration (AAC may include padding).
    static func decodeFile(_ url: URL) async throws -> [Float] {
        try Task.checkCancellation()
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard format.channelCount <= 2, (8000...192000).contains(format.sampleRate),
              file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw NeuError.recording
        }
        guard let target = AVAudioFormat(standardFormatWithSampleRate: Double(NeuReferenceAudio.sampleRate), channels: 1),
              let converter = AVAudioConverter(from: format, to: target),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 4096),
              let channel = output.floatChannelData?[0] else { throw NeuError.recording }
        let input = FileInput(file, buffer)
        var audio = [Float]()
        while audio.count < NeuReferenceAudio.maximumSamples {
            try Task.checkCancellation()
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { count, state in input.read(count, state) }
            let count = Int(output.frameLength)
            guard error == nil, !input.failed, status != .error else {
                throw NeuError.recording
            }
            try NeuReferenceAudio.append(UnsafeBufferPointer(start: channel, count: count), to: &audio)
            if status == .endOfStream { break }
            guard count > 0 else { throw NeuError.recording }
        }
        guard !audio.isEmpty else { throw NeuError.recording }
        return audio
    }

    // The converter calls this synchronously. Honor its requested frame count and flush at EOF.
    private final class FileInput: @unchecked Sendable {
        let file: AVAudioFile
        let buffer: AVAudioPCMBuffer
        var failed = false

        init(_ file: AVAudioFile, _ buffer: AVAudioPCMBuffer) {
            self.file = file
            self.buffer = buffer
        }

        func read(_ count: AVAudioPacketCount, _ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
            do {
                if file.framePosition >= file.length { status.pointee = .endOfStream; return nil }
                try file.read(into: buffer, frameCount: min(count, buffer.frameCapacity))
                if buffer.frameLength > 0 {
                    status.pointee = .haveData
                    return buffer
                }
            } catch { failed = true }
            status.pointee = .endOfStream
            return nil
        }
    }
}
