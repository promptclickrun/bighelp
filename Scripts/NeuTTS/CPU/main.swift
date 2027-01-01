// Local CPU validation. Never emit or persist synthesized audio.
import Foundation
internal import NeuTTS

@MainActor
func stream(_ voice: NeuVoice, runtime: any NeuRuntime, cancel: Bool = false) async throws {
    let pcm = NeuPCM()
    let start = ProcessInfo.processInfo.systemUptime
    var packets = 0
    var count = 0
    var first = 0.0
    var peak: Float = 0
    do {
        try await pcm.play(NeuAccess.sample(voice.language), voice: voice, runtime: runtime) { samples, done in
            defer { done() }
            if packets == 0 { first = ProcessInfo.processInfo.systemUptime - start }
            packets += 1
            count += samples.count
            precondition((1...2400).contains(samples.count))
            for sample in samples {
                precondition(sample.isFinite)
                peak = max(peak, abs(sample))
            }
            if cancel { pcm.stop() }
        }
        precondition(!cancel && packets > 1 && count < 720000 && peak > 0.0001)
        print(voice.name, voice.language, "packets", packets, "samples", count,
              "first ms", Int(first * 1000), "total ms", Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
    } catch {
        guard cancel, packets == 1 else { throw error }
        print("Stopped after first packet, return ms", Int((ProcessInfo.processInfo.systemUptime - start - first) * 1000))
    }
}

precondition(neutts_telemetry_enabled() == 0 && String(cString: neutts_telemetry_url()).isEmpty)
print("Runtime", String(cString: neutts_version()), "reporting disabled")
if CommandLine.arguments[2] == "transfer" {
    precondition(NeuInstall.downloadEnabled)
    let assets = URL(fileURLWithPath: CommandLine.arguments[1])
    let transport: NeuInstall.Fetch = { url, size, target, report in
        precondition(url.absoluteString.hasPrefix("https://github.com/promptclickrun/bighelp/releases/download/neutts-mini-1-63e0677-v1/"))
        let data = try Data(contentsOf: assets.appending(path: url.lastPathComponent))
        precondition(data.count == size)
        report(0.5)
        try data.write(to: target)
        report(1)
    }
    let store = NeuInstall()
    let base = try await store.download(encoder: false, japanese: false, report: { _ in }, fetch: transport)
    precondition(!base.hasEncoder && base.languages.count == 8)
    for mode in ["tamper", "truncate", "oversize", "interrupt", "cancel"] {
        let task = Task {
            try await store.download(encoder: true, japanese: false, report: { _ in }) { url, size, target, progress in
                precondition(url.lastPathComponent == "neutts-voice-encoder-q8_0.gguf")
                if mode == "interrupt" { throw URLError(.networkConnectionLost) }
                if mode == "cancel" { withUnsafeCurrentTask { $0?.cancel() } }
                let delta = mode == "truncate" ? -1 : mode == "oversize" ? 1 : 0
                try Data(repeating: 0, count: size + delta).write(to: target)
            }
        }
        do { _ = try await task.value; fatalError("Accepted " + mode) }
        catch { if mode == "cancel" { precondition(error is CancellationError) } }
        let reopened = try await NeuInstall().resolve()
        precondition(!reopened.hasEncoder && reopened.languages.count == 8)
    }
    let upgraded = try await store.download(encoder: true, japanese: true, report: { _ in }, fetch: transport)
    precondition(upgraded.hasEncoder && upgraded.languages.count == 9)
    let models = URL.applicationSupportDirectory.appending(path: "NeuLocal/models")
    for path in ["japanese/char.bin", "neutts-decoder-q8_0.gguf", "neutts-voice-encoder-q8_0.gguf"] {
        let file = models.appending(path: path)
        if path.hasPrefix("japanese/") {
            let handle = try FileHandle(forWritingTo: file)
            try handle.write(contentsOf: Data([0xff, 0xff, 0xff, 0xff]))
            try handle.close()
        } else { try FileManager.default.removeItem(at: file) }
        let repaired = try await store.download(encoder: true, japanese: true, report: { _ in }) {
            url, size, target, report in
            precondition(url.lastPathComponent == path.replacingOccurrences(of: "/", with: "-"))
            try await transport(url, size, target, report)
        }
        precondition(repaired.hasEncoder && repaired.languages.count == 9)
    }
    let offline = try await NeuInstall().prepare(encoder: true, japanese: true, report: { _ in })
    precondition(offline.hasEncoder && offline.languages.contains("ja"))
    print("Repaired corrupt dictionary, missing decoder and missing encoder independently and reopened offline")
    try await store.remove()
    print("Base, add-ons, tampering, truncation, oversize, interruption, cancellation, offline reopen and retry passed")
    exit(0)
}
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let install = NeuInstall()
if CommandLine.arguments[2] == "download" {
    let base = try await install.download(encoder: false, japanese: false, report: { _ in })
    precondition(base.languages.count == 8 && !base.hasEncoder)
    print("Downloaded and installed base through URLSession")
    let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let interrupted = Task {
        defer { signal.finish() }
        return try await install.download(encoder: true, japanese: false) { _ in signal.yield(()) }
    }
    var started = false
    for await _ in events {
        started = true
        interrupted.cancel()
        break
    }
    do { _ = try await interrupted.value; fatalError("Ignored live cancellation") }
    catch {
        precondition(started && (error is CancellationError || (error as? URLError)?.code == .cancelled))
    }
    let retained = try await NeuInstall().resolve()
    precondition(retained.languages.count == 8 && !retained.hasEncoder)
    print("Cancelled live encoder download and reopened original base")
    let all = try await install.download(encoder: true, japanese: true, report: { _ in })
    precondition(all.hasEncoder && all.languages.count == 9)
    print("Downloaded and installed encoder and Japanese")
    exit(0)
}
let runtime = try await install.resolve(importing: CommandLine.arguments[2] == "live" ? nil : folder)
if CommandLine.arguments[2] == "reference-end" {
    // Only this synthetic fixture intentionally mismatches the transcript. The encoder
    // places the duplicate word in one 20 ms tick at the end of the reference.
    let file = URL(fileURLWithPath: CommandLine.arguments[3])
    let pcm = try Data(contentsOf: file).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    guard let end = pcm.lastIndex(where: { abs(Int($0)) > 500 }) else { fatalError("Silent fixture") }
    let samples = pcm[..<end].map { Float($0) / 32768 }
    let words = CommandLine.arguments[4]
    let voice = try await NeuEnrollment.encode(runtime, audio: samples, transcript: words + " Fact.",
                                               language: "en", name: "Synthetic", consent: true)
    let alternate = try NeuVoice.custom(name: "Alternate", language: "en", transcript: words + " Packed.",
                                        representation: voice.representation, consent: true)
    // Isolate the final transcript unit. Independently encoding a second clip can
    // change earlier word timings too, even for the same recording.
    @MainActor func preview(_ reference: NeuVoice) async throws -> [Float] {
        var audio = [Float]()
        try await NeuPCM().play(NeuAccess.sample("en"), voice: reference, runtime: runtime) { packet, done in
            audio.append(contentsOf: packet)
            done()
        }
        precondition(audio.count > 12_000 && audio.contains { abs($0) > 0.01 })
        return audio
    }
    let first = try await preview(voice)
    let second = try await preview(alternate)
    guard first == second else {
        print("Collapsed reference word changed preview audio")
        exit(1)
    }
    print("Collapsed reference word did not affect the preview:", first.count, "samples")
    exit(0)
}
for entry in NeuPreset.all {
    let voice = try await NeuAccess.voice(entry.id, runtime: runtime)
    precondition(voice.language == entry.language && !voice.representation.isEmpty)
}
print("Verified", NeuPreset.all.count, "presets.", runtime.languages.count, "languages. Encoder", runtime.hasEncoder)
let cold = try await NeuInstall().resolve()
let english = try await NeuAccess.voice("arthur", runtime: cold)
if CommandLine.arguments[2] == "import-only" {
    try await install.remove()
    print("Offline re-open and removal passed. No synthesis requested.")
} else {
    for entry in NeuPreset.all where cold.languages.contains(entry.language) {
        try await stream(NeuAccess.voice(entry.id, runtime: cold), runtime: cold)
    }
    try await stream(english, runtime: cold, cancel: true)
    try await stream(english, runtime: cold)
    if cold.hasEncoder {
        let file = URL(fileURLWithPath: CommandLine.arguments[3])
        let samples = try Data(contentsOf: file).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let started = ProcessInfo.processInfo.systemUptime
        let clone = try await NeuEnrollment.encode(cold, audio: samples, transcript: CommandLine.arguments[4],
                                                  language: "en", name: "Synthetic fixture", consent: true)
        print("Synthetic reference samples", samples.count, "encoded bytes", clone.representation.count,
              "encode ms", Int((ProcessInfo.processInfo.systemUptime - started) * 1000))
        try await stream(clone, runtime: cold)
        try await NeuLibrary.shared.save(clone)
        let saved = try await NeuAccess.voice(clone.id, runtime: cold)
        precondition(saved.representation == clone.representation && saved.transcript == clone.transcript)
        try await stream(saved, runtime: cold)
        try await NeuLibrary.shared.remove(clone.id)
    }
    try await install.remove()
}
