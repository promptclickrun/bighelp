import Foundation
import CryptoKit

/// No trust-on-first-use. Hashes come exclusively from a reviewed build resource.
/// The system picker supplies files, never a manifest, framework or executable.
actor NeuInstall {
    static let shared = NeuInstall()
    private struct Approval: Decodable {
        let revision: String
        let hashes: [String: String]
        let transcripts: [String: String]
        let presets: [String: Data]
    }
    private static let manifest = Bundle.main.url(forResource: "NeuApproved", withExtension: "json")
    static var available: Bool {
        #if canImport(NeuTTS) && os(iOS) && !targetEnvironment(macCatalyst)
        NeuNative.reportingDisabled && manifest != nil && Bundle.main.url(forResource: "NeuTerms", withExtension: "txt") != nil
        #else
        false
        #endif
    }

    private let root = URL.applicationSupportDirectory.appending(path: "NeuLocal")
    private var cached: (any NeuRuntime)?

    func remove() throws {
        cached = nil
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func resolve(importing source: URL? = nil) throws -> any NeuRuntime {
        #if canImport(NeuTTS) && os(iOS) && !targetEnvironment(macCatalyst)
        if source == nil, let cached { return cached }
        guard Self.available, let manifest = Self.manifest,
              let frontend = Bundle(identifier: "com.neuphonic.NeuTTS")?.url(forResource: "neutts-data", withExtension: nil)
        else { throw NeuError.unavailable }
        let approval = try JSONDecoder().decode(Approval.self, from: Data(contentsOf: manifest))
        let required = ["neutts-backbone-q8_0.gguf", "neutts-decoder-q8_0.gguf"]
        guard approval.revision == "63e0677cc343cc022d7ed74c61530c768868de39",
              required.allSatisfy({ approval.hashes[$0] != nil }), approval.hashes.count <= 128
        else { throw NeuError.unavailable }
        let manager = FileManager.default
        var directory = root
        let installed = root.appending(path: "models")
        let staging = root.appending(path: "pending")
        let access = source?.startAccessingSecurityScopedResource() == true
        defer {
            if access { source?.stopAccessingSecurityScopedResource() }
            if source != nil { try? manager.removeItem(at: staging) }
        }
        if source != nil {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            if manager.fileExists(atPath: staging.path) { try manager.removeItem(at: staging) }
            try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        }
        let from = source ?? installed
        let encoder = "neutts-voice-encoder-q8_0.gguf"
        let japanese = manager.fileExists(atPath: from.appending(path: "japanese/sys.dic").path)
            && approval.hashes["japanese/sys.dic"] != nil
        var hasEncoder = false
        var budget = 270_000_000
        var presets = [String: NeuVoice]()
        for (path, expected) in approval.hashes {
            try Task.checkCancellation()
            if path.hasPrefix("japanese/"), !japanese { continue }
            let file = from.appending(path: path)
            if path == encoder, !manager.fileExists(atPath: file.path) { continue }
            // Public encodings and their transcripts come together from the reviewed build.
            // Users only need the original model download, with no extra voice files.
            if path.hasSuffix(".mtv") {
                let id = file.deletingPathExtension().lastPathComponent
                guard let data = approval.presets[id], (1...1_048_576).contains(data.count),
                      SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == expected,
                      let text = approval.transcripts[id], let preset = NeuPreset.all.first(where: { $0.id == id })
                else { throw NeuError.invalidVoice }
                presets[id] = NeuVoice(id: id, name: id.capitalized, language: preset.language,
                                       transcript: text, representation: data, consentDate: nil)
                continue
            }
            let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true,
                  file.resolvingSymlinksInPath().path.hasPrefix(from.resolvingSymlinksInPath().path + "/"),
                  let size = info.fileSize, size > 0, size <= budget else { throw NeuError.unavailable }
            budget -= size
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var data = Data()
            while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
                try Task.checkCancellation()
                guard data.count + chunk.count <= size else { throw NeuError.unavailable }
                data.append(chunk)
            }
            guard data.count == size, SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == expected
            else { throw NeuError.unavailable }
            if source != nil {
                let output = staging.appending(path: path)
                try manager.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: output, options: [.atomic, .completeFileProtection])
            }
            if path == encoder { hasEncoder = true }
        }
        guard presets.count == 20 else { throw NeuError.invalidVoice }
        try Task.checkCancellation()
        if source != nil {
            if manager.fileExists(atPath: installed.path) {
                _ = try manager.replaceItemAt(installed, withItemAt: staging)
            } else {
                try manager.moveItem(at: staging, to: installed)
            }
        }
        let languages = Set(presets.values.map(\.language)).subtracting(japanese ? [] : ["ja"])
        let runtime = NeuNative(folder: installed, frontend: frontend, languages: languages,
                                hasEncoder: hasEncoder, presets: presets)
        cached = runtime
        return runtime
        #else
        throw NeuError.unavailable
        #endif
    }
}
