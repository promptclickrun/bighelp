import Foundation
import CryptoKit
internal import CTinyASR

/// Release metadata is part of the signed app. The network supplies data only.
struct TinyPack: Sendable {
    static let revision = "c2e03f26442ab2e4b9e14c3919a85eede2f86d84"
    static let languages = ["en", "es", "it", "pt", "fr", "de"]
    static let languageKey = "bighelp.tiny.language"
    static var selected: String { UserDefaults.standard.string(forKey: languageKey) ?? "en" }
    let file: String
    let compressed: Int
    let size: Int
    let digest: String

    static let vad = TinyPack(file: "silero_vad.onnx", compressed: 1936861, size: 2204103,
        digest: "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31")
    static func model(_ language: String) -> TinyPack {
        if language == "fr" || language == "de" {
            return TinyPack(file: "fr-de.tzf", compressed: 32274593, size: 37013290,
                digest: "18d414e8063fc51930fde88790432d1072043f8a23962c494371471d3cdbb4dc")
        }
        return TinyPack(file: "en-es-it-pt.tzf", compressed: 32201841, size: 36923569,
            digest: "93d31b5893148bc52012611ad0075fd84d1b51eee5b32bac8fca39fa1c8afdf3")
    }

    static var root: URL { URL.applicationSupportDirectory.appending(path: "TinyASR") }
    var path: URL { Self.root.appending(path: Self.revision).appending(path: file) }
    var exists: Bool { FileManager.default.fileExists(atPath: path.path) }

    func verify(_ data: Data) throws {
        guard data.count == size,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest
        else { throw TinyRecognizer.Failure.model }
    }

    func checkedFile() throws -> URL {
        guard try path.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else {
            throw TinyRecognizer.Failure.model
        }
        try verify(Data(contentsOf: path, options: .mappedIfSafe))
        return path
    }

    func unpack(_ input: Data) throws -> Data {
        guard input.count == compressed else { throw TinyRecognizer.Failure.model }
        var data = Data(count: size)
        let success = data.withUnsafeMutableBytes { dest in
            input.withUnsafeBytes { src in
                bighelp_gunzip(src.bindMemory(to: UInt8.self).baseAddress, UInt32(compressed),
                               dest.bindMemory(to: UInt8.self).baseAddress, UInt32(size))
            }
        }
        guard success == 1 else { throw TinyRecognizer.Failure.model }
        try verify(data)
        return data
    }

    func install() async throws {
        if (try? checkedFile()) != nil { return }
        try Task.checkCancellation()
        let url = URL(string: "https://raw.githubusercontent.com/dkaraush/tinyasr/\(Self.revision)/models/\(file).gz")!
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == url,
              response.expectedContentLength < 0 || response.expectedContentLength == compressed
        else { throw TinyRecognizer.Failure.model }
        var input = Data()
        input.reserveCapacity(compressed)
        for try await byte in bytes {
            guard input.count < compressed else { throw TinyRecognizer.Failure.model }
            if input.count % 65536 == 0 { try Task.checkCancellation() }
            input.append(byte)
        }
        try Task.checkCancellation()
        let data = try unpack(input)
        try Task.checkCancellation()
        try data.write(to: path, options: .atomic)
    }
}

actor TinyPackStore {
    static let shared = TinyPackStore()
    private var installing = false

    func install(language: String) async throws {
        guard !installing, TinyPack.languages.contains(language) else { throw TinyRecognizer.Failure.model }
        installing = true
        defer { installing = false }
        let model = TinyPack.model(language)
        var root = TinyPack.root
        let files = FileManager.default
        try files.createDirectory(at: model.path.deletingLastPathComponent(), withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        for old in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            where old.lastPathComponent != TinyPack.revision {
            try files.removeItem(at: old)
        }
        try await TinyPack.vad.install()
        try await model.install()
    }

    func remove() throws {
        guard !installing else { throw TinyRecognizer.Failure.model }
        if FileManager.default.fileExists(atPath: TinyPack.root.path) {
            try FileManager.default.removeItem(at: TinyPack.root)
        }
    }
}

/// Serialize cold loads so rapid stop/restart cannot unpack several copies concurrently.
/// Each recognition session then has a single, independent worker.
actor TinyLoader {
    static let shared = TinyLoader()

    func open(language: String) throws -> sending TinyRecognizer {
        try Task.checkCancellation()
        let model = try TinyPack.model(language).checkedFile()
        let vad = try TinyPack.vad.checkedFile()
        try Task.checkCancellation()
        return try TinyRecognizer(asr: model, vad: vad, language: language)
    }
}
