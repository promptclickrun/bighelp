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
        print("Stopped after first packet")
    }
}

precondition(neutts_telemetry_enabled() == 0 && String(cString: neutts_telemetry_url()).isEmpty)
print("Runtime", String(cString: neutts_version()), "reporting disabled")
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let install = NeuInstall()
let runtime = try await install.resolve(importing: folder)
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
        let clone = try await NeuEnrollment.encode(cold, audio: samples, transcript: CommandLine.arguments[4],
                                                  language: "en", name: "Synthetic fixture", consent: true)
        try await stream(clone, runtime: cold)
        try await NeuLibrary.shared.save(clone)
        let saved = try await NeuAccess.voice(clone.id, runtime: cold)
        precondition(saved.representation == clone.representation && saved.transcript == clone.transcript)
        try await stream(saved, runtime: cold)
        try await NeuLibrary.shared.remove(clone.id)
    }
    try await install.remove()
}
