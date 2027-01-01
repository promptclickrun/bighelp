import Foundation

struct NeuPreset: Decodable, Sendable, Identifiable {
    let id: String
    let language: String
    static func decode(_ data: Data) throws -> [Self] {
        try JSONDecoder().decode([Self].self, from: data)
    }
    static let all: [Self] = {
        guard let url = Bundle.main.url(forResource: "NeuPresets", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? decode(data)) ?? []
    }()
}

enum NeuError: LocalizedError {
    case unavailable, invalidVoice, recording, reference, playback
    var errorDescription: String? {
        switch self {
        case .unavailable: "NeuTTS needs a licensed model and runtime on this device."
        case .invalidVoice: "Choose a voice, check the transcript and confirm permission."
        case .recording: "Choose a readable M4A, WAV, MP3, AAC or FLAC file with one or two channels."
        case .reference: "Check that the words match the start of the recording. Use clear speech from one person without long pauses."
        case .playback: "The synthetic voice could not play. Try again."
        }
    }
}

/// The model's private encoding and its exact transcript move together. No input audio is stored.
struct NeuVoice: Codable, Sendable, Identifiable {
    let id: String
    var name: String
    let language: String
    let transcript: String
    let representation: Data
    let consentDate: Date?

    static func custom(name: String, language: String, transcript: String, representation: Data,
                       consent: Bool) throws -> Self {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard consent, !label.isEmpty, label.count <= 80, !words.isEmpty, words.utf8.count <= 4096,
              !words.contains("\0"), !language.isEmpty, (1...1_048_576).contains(representation.count)
        else { throw NeuError.invalidVoice }
        return Self(id: UUID().uuidString, name: label, language: language,
                    transcript: words, representation: representation, consentDate: Date())
    }
}

actor NeuLibrary {
    static let shared = NeuLibrary(root: FileManager.default.urls(for: .applicationSupportDirectory,
                                                                 in: .userDomainMask)[0].appendingPathComponent("NeuVoices"))
    private let root: URL
    init(root: URL) { self.root = root }

    func voices() throws -> [NeuVoice] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.compactMap { try? load($0.deletingPathExtension().lastPathComponent) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func url(_ id: String) throws -> URL {
        guard UUID(uuidString: id) != nil else { throw NeuError.invalidVoice }
        return root.appendingPathComponent(id + ".json")
    }

    func load(_ id: String) throws -> NeuVoice {
        let voice = try JSONDecoder().decode(NeuVoice.self, from: Data(contentsOf: url(id)))
        guard voice.id == id, voice.consentDate != nil else { throw NeuError.invalidVoice }
        return voice
    }

    func save(_ voice: NeuVoice) throws {
        guard voice.consentDate != nil else { throw NeuError.invalidVoice }
        var directory = root
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        #if !os(Linux)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        #endif
        let file = try url(voice.id)
        guard try FileManager.default.fileExists(atPath: file.path) || voices().count < 32
        else { throw NeuError.invalidVoice }
        let data = try JSONEncoder().encode(voice)
        #if os(Linux)
        try data.write(to: file, options: .atomic)
        #else
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        #endif
    }

    func rename(_ id: String, to name: String) throws {
        var voice = try load(id)
        voice.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !voice.name.isEmpty, voice.name.count <= 80 else { throw NeuError.invalidVoice }
        try save(voice)
    }

    func remove(_ id: String) throws {
        try FileManager.default.removeItem(at: url(id))
    }
}

/// Issued only for an approved runtime and verified artifacts. No network or user-supplied code.
protocol NeuRuntime: Sendable {
    var languages: Set<String> { get }
    var hasEncoder: Bool { get }
    func preset(_ id: String) throws -> NeuVoice
    func encode(_ samples: [Float], transcript: String, language: String) throws -> Data
    func synthesize(_ text: String, voice: NeuVoice, emit: @escaping @Sendable ([Float]) -> Bool) throws
}

enum NeuAccess {
    static let modelID = "neutts-mini-1"
    static let providerID = "device-" + modelID
}

extension NeuAccess {
    static func sample(_ language: String) -> String {
        switch language {
        case "de": "Heute ist ein schöner Tag."
        case "es": "Hoy es un día bonito."
        case "fr": "Il fait beau aujourd’hui."
        case "it": "Oggi è una bella giornata."
        case "ja": "今日はいい天気です。"
        case "ko": "오늘은 날씨가 좋아요."
        case "pt": "Hoje está um lindo dia."
        case "zh": "今天天气很好。"
        default: "It is a lovely day today."
        }
    }

    static func voice(_ id: String, runtime: any NeuRuntime) async throws -> NeuVoice {
        if UUID(uuidString: id) != nil { return try await NeuLibrary.shared.load(id) }
        guard NeuPreset.all.contains(where: { $0.id == id }) else { throw NeuError.invalidVoice }
        return try runtime.preset(id)
    }
}

/// The decoder takes this prefix once, before recognition. Never truncate during encoding:
/// that would pair a shorter recording with words from a different time range.
enum NeuReferenceAudio {
    static let sampleRate = 16_000
    static let maximumSeconds = 20
    static let maximumSamples = maximumSeconds * sampleRate

    static func append(_ packet: UnsafeBufferPointer<Float>, to audio: inout [Float]) throws {
        try Task.checkCancellation()
        guard audio.count <= maximumSamples else { throw NeuError.reference }
        for sample in packet.prefix(maximumSamples - audio.count) {
            guard sample.isFinite else { throw NeuError.recording }
            audio.append(min(1, max(-1, sample)))
        }
    }

    static func accepts(_ audio: [Float]) -> Bool {
        (1...maximumSamples).contains(audio.count) && audio.allSatisfy { (-1...1).contains($0) }
    }
}

enum NeuEnrollment {
    static func encode(_ runtime: any NeuRuntime, audio: [Float], transcript: String,
                       language: String, name: String, consent: Bool) async throws -> NeuVoice {
        try Task.checkCancellation()
        let words = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard consent, runtime.hasEncoder, runtime.languages.contains(language),
              NeuReferenceAudio.accepts(audio), !words.isEmpty, !label.isEmpty, label.count <= 80,
              !words.contains("\0"), words.utf8.count <= 4096 else { throw NeuError.invalidVoice }
        let data = try runtime.encode(audio, transcript: words, language: language)
        try Task.checkCancellation()
        return try NeuVoice.custom(name: name, language: language, transcript: words,
                                   representation: data, consent: consent)
    }
}
