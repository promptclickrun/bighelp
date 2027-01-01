import AVFoundation

enum NeuReference {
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
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard format.channelCount <= 2, (8000...192000).contains(format.sampleRate),
              (3...20).contains(Double(file.length) / format.sampleRate),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw NeuError.recording
        }
        guard let target = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let converter = AVAudioConverter(from: format, to: target),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 4096),
              let channel = output.floatChannelData?[0] else { throw NeuError.recording }
        let input = FileInput(file, buffer)
        var audio = [Float]()
        while true {
            try Task.checkCancellation()
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { count, state in input.read(count, state) }
            let count = Int(output.frameLength)
            guard error == nil, !input.failed, status != .error, audio.count + count <= 320000 else {
                throw NeuError.recording
            }
            audio.append(contentsOf: UnsafeBufferPointer(start: channel, count: count))
            if status == .endOfStream { break }
            guard count > 0 else { throw NeuError.recording }
        }
        guard audio.count >= 48000 else { throw NeuError.recording }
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
