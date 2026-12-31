import AVFoundation

@MainActor
final class NeuPlayer {
    private var stream: NeuPCM?
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var claim: VoiceAudioSessionClaim?

    init() { engine.attach(player) }

    func stop() {
        stream?.stop()
        stream = nil
        player.stop()
        engine.stop()
        claim?.release()
        claim = nil
    }

    func play(_ text: String, voice: NeuVoice, runtime: any NeuRuntime, use: VoiceAudioUse,
              event: @escaping @MainActor (VoicePlaybackEvent) -> Void = { _ in }) async throws {
        stop()
        try Task.checkCancellation()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)
        else { throw NeuError.playback }
        let stream = NeuPCM()
        self.stream = stream
        defer { if self.stream === stream { stop() } }
        claim = try VoiceAudioSessionCoordinator.shared.acquire(for: use)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.start()
        var started = false
        do {
            try await stream.play(text, voice: voice, runtime: runtime) { [weak self] packet, done in
                guard let self, self.stream === stream, self.engine.isRunning,
                      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(packet.count)),
                      let channel = buffer.floatChannelData?[0] else { stream.stop(); done(); return }
                buffer.frameLength = buffer.frameCapacity
                packet.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: packet.count) }
                self.player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in done() }
                if !started {
                    started = true
                    self.player.play()
                    event(.started)
                }
            }
            guard started else { throw NeuError.playback }
            event(.finished)
        } catch {
            event(.failed)
            throw error
        }
    }
}
