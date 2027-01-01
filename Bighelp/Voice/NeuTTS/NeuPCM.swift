import Foundation

/// Backpressure for a synchronous native producer. Only the private dispatch worker waits.
/// A buffer holds at most 100 ms. The player acknowledges it after playback, not scheduling.
final class NeuPCM: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private let slots = DispatchSemaphore(value: 4)
    private let drained = DispatchGroup()
    private let queue = DispatchQueue(label: "bighelp.synthetic.pcm", qos: .userInitiated)
    private var active: Bool { lock.withLock { !stopped } }
    func stop() { lock.withLock { stopped = true } }

    typealias Consumer = @MainActor @Sendable ([Float], @escaping @Sendable () -> Void) -> Void

    private func push(_ samples: [Float], to consume: @escaping Consumer) -> Bool {
        for i in stride(from: 0, to: samples.count, by: 2400) {
            guard active, slots.wait(timeout: .now() + 3) == .success else {
                stop()
                return false
            }
            // Stop can release a queued buffer while we wait. Until the packet
            // is handed off below, this worker still owns the acquired slot.
            guard active else {
                slots.signal()
                return false
            }
            let packet = Array(samples[i..<min(i + 2400, samples.count)])
            drained.enter()
            DispatchQueue.main.async {
                let finished: @Sendable () -> Void = { self.slots.signal(); self.drained.leave() }
                guard self.active else { finished(); return }
                consume(packet, finished)
            }
        }
        return active
    }

    func play(_ text: String, voice: NeuVoice, runtime: any NeuRuntime,
              consume: @escaping Consumer) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
                queue.async {
                    do {
                        guard self.active else { throw CancellationError() }
                        try runtime.synthesize(text, voice: voice) { self.push($0, to: consume) }
                        for _ in 0..<15 {
                            if !self.active || self.drained.wait(timeout: .now() + 0.2) == .success { break }
                        }
                        guard self.drained.wait(timeout: .now()) == .success else { throw NeuError.playback }
                        guard self.active else { throw CancellationError() }
                        result.resume()
                    } catch { result.resume(throwing: error) }
                }
            }
        } onCancel: { self.stop() }
    }
}
