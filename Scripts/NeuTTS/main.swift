import Foundation

struct Fixture: NeuRuntime {
    var hasEncoder = false
    let languages: Set<String> = ["en"]
    func preset(_ id: String) throws -> NeuVoice { throw NeuError.unavailable }
    func encode(_ samples: [Float], transcript: String, language: String) throws -> Data {
        guard hasEncoder, transcript == "Hello", language == "en" else { throw NeuError.invalidVoice }
        return Data([1, 2, 3])
    }
    func synthesize(_ text: String, voice: NeuVoice, emit: @escaping @Sendable ([Float]) -> Bool) throws {
        // More than the queue can hold. This would time out if playback waited for synthesis.
        for n in 0..<12 {
            guard emit(Array(repeating: Float(n)/12, count: 2400)) else { throw CancellationError() }
        }
    }
}

let catalog = try NeuPreset.decode(Data(contentsOf: URL(fileURLWithPath: "Bighelp/Resources/NeuPresets.json")))
precondition(Set(catalog.map(\.id)).count == 20 && Set(catalog.map(\.language)).count == 9)
let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
defer { try? FileManager.default.removeItem(at: root) }
let library = NeuLibrary(root: root)
func create(_ consent: Bool) throws -> NeuVoice {
    try NeuVoice.custom(name: "Test", language: "en", transcript: "Hello", representation: Data([1]), consent: consent)
}
precondition((try? create(false)) == nil)
let audio = Array(repeating: Float(0.01), count: 80000)
let noEncoder = try? await NeuEnrollment.encode(Fixture(), audio: audio, transcript: "Hello",
                                               language: "en", name: "Test", consent: true)
precondition(noEncoder == nil)
let sample = try await NeuEnrollment.encode(Fixture(hasEncoder: true), audio: audio, transcript: "Hello",
                                            language: "en", name: "Test", consent: true)
precondition(sample.representation == Data([1, 2, 3]))
precondition(!FileManager.default.fileExists(atPath: root.path))
try await library.save(sample)
try await library.rename(sample.id, to: "Test B")
let saved = try await library.load(sample.id)
precondition(saved.name == "Test B" && saved.transcript == "Hello")
let player = NeuPCM()
var count = 0
try await player.play("Hello", voice: saved, runtime: Fixture()) { samples, done in
    precondition(samples.first == Float(count)/12 && samples.count == 2400)
    count += 1
    done()
}
precondition(count == 12)
let interrupted = NeuPCM()
do {
    try await interrupted.play("Hello", voice: saved, runtime: Fixture()) { _, done in interrupted.stop(); done() }
    fatalError("Did not interrupt")
} catch is CancellationError {}
// Keep all four packets in flight until stop. A fifth packet is waiting for
// a slot when the player returns the queued buffers during teardown.
@MainActor
func interruptFullQueue() async throws {
    let stream = NeuPCM()
    var held: [@Sendable () -> Void] = []
    let (full, notify) = AsyncStream<Void>.makeStream()
    let playback = Task { @MainActor in
        defer { notify.finish() }
        try await stream.play("Hello", voice: saved, runtime: Fixture()) { _, done in
            held.append(done)
            if held.count == 4 { notify.yield(()) }
        }
    }
    for await _ in full { break }
    try await Task.sleep(for: .milliseconds(30))
    stream.stop()
    for done in held { done() }
    do {
        try await playback.value
        fatalError("Stopped audio continued")
    } catch is CancellationError {}
    precondition(held.count == 4)
}
try await interruptFullQueue()
print("Full PCM queue stopped safely")
try await library.remove(saved.id)
let deleted = try? await library.load(saved.id)
precondition(deleted == nil)
print("20 presets, 9 languages, consent, explicit save, rename, ordered PCM, cancellation, deletion passed")
