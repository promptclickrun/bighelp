#if canImport(NeuTTS)
import Foundation
internal import NeuTTS

/// Files are supplied by the app's licensed artifact verifier only.
/// Open and close all native handles on the calling worker.
struct NeuNative: NeuRuntime {
    let folder: URL
    let frontend: URL
    let languages: Set<String>
    let hasEncoder: Bool
    let presets: [String: NeuVoice]

    func preset(_ id: String) throws -> NeuVoice {
        guard let voice = presets[id] else { throw NeuError.invalidVoice }
        return voice
    }

    static var reportingDisabled: Bool {
        guard neutts_telemetry_enabled() == 0, let endpoint = neutts_telemetry_url() else { return false }
        return endpoint.pointee == 0
    }

    private func withModel<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        guard Self.reportingDisabled else { throw NeuError.unavailable }
        var options = neutts_options_default()
        options.telemetry = 0
        var model: OpaquePointer?
        let status = frontend.path.withCString { path in
            options.data_dir = path
            return neutts_model_open(folder.appendingPathComponent("neutts-backbone-q8_0.gguf").path,
                                     folder.appendingPathComponent("neutts-decoder-q8_0.gguf").path,
                                     &options, &model)
        }
        guard status == NEUTTS_OK, let model else { throw NeuError.unavailable }
        defer { neutts_model_close(model) }
        return try body(model)
    }

    private func temporary<T>(_ body: (URL) throws -> T) throws -> T {
        let files = FileManager.default
        let dir = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: dir) }
        return try body(dir.appendingPathComponent("reference.mtv"))
    }

    func encode(_ samples: [Float], transcript: String, language: String) throws -> Data {
        guard hasEncoder, languages.contains(language) else { throw NeuError.unavailable }
        guard NeuReferenceAudio.accepts(samples) else { throw NeuError.reference }
        try Task.checkCancellation()
        return try withModel { model in
            try temporary { output in
                let encoder = folder.appendingPathComponent("neutts-voice-encoder-q8_0.gguf")
                try Task.checkCancellation()
                guard neutts_voice_create(model, encoder.path, samples, samples.count,
                                          Int32(NeuReferenceAudio.sampleRate), transcript,
                                          language, output.path) == NEUTTS_OK else { throw NeuError.reference }
                try Task.checkCancellation()
                return try Data(contentsOf: output)
            }
        }
    }

    private final class Sink {
        let emit: @Sendable ([Float]) -> Bool
        init(_ emit: @escaping @Sendable ([Float]) -> Bool) { self.emit = emit }
    }

    func synthesize(_ text: String, voice: NeuVoice, emit: @escaping @Sendable ([Float]) -> Bool) throws {
        try withModel { model in
            try temporary { reference in
                try voice.representation.write(to: reference)
                var speaker: OpaquePointer?
                guard neutts_voice_open(model, reference.path, voice.transcript, voice.language,
                                        &speaker) == NEUTTS_OK, let speaker else { throw NeuError.invalidVoice }
                defer { neutts_voice_close(speaker) }
                let sink = Sink(emit)
                let status = withExtendedLifetime(sink) {
                    neutts_synthesize_stream(model, speaker, text, voice.language, 0, { samples, count, context in
                        guard let samples, let context, count > 0, count <= 720000 else { return 0 }
                        let sink = Unmanaged<Sink>.fromOpaque(context).takeUnretainedValue()
                        return sink.emit(Array(UnsafeBufferPointer(start: samples, count: count))) ? 1 : 0
                    }, Unmanaged.passUnretained(sink).toOpaque(), nil)
                }
                guard status == NEUTTS_OK else { throw NeuError.playback }
            }
        }
    }
}
#endif
