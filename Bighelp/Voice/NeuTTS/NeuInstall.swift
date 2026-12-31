import Foundation
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif

/// No trust-on-first-use. Hashes come exclusively from a reviewed build resource.
/// The system picker supplies files, never a manifest, framework or executable.
actor NeuInstall {
    static let shared = NeuInstall()
    private struct Approval: Decodable {
        let sizes: [String: Int]?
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

    private var transferring = false
    private static let encoderName = "neutts-voice-encoder-q8_0.gguf"
    private static let release = URL(string: "https://github.com/promptclickrun/bighelp/releases/download/neutts-mini-1-63e0677-v1/")!

    private static func approved() throws -> Approval {
        guard let manifest else { throw NeuError.unavailable }
        let approval = try JSONDecoder().decode(Approval.self, from: Data(contentsOf: manifest))
        guard approval.revision == "63e0677cc343cc022d7ed74c61530c768868de39",
              approval.hashes.count <= 128,
              approval.hashes["neutts-backbone-q8_0.gguf"] != nil,
              approval.hashes["neutts-decoder-q8_0.gguf"] != nil else { throw NeuError.unavailable }
        return approval
    }

    static let downloadEnabled: Bool = {
        guard let approval = try? approved(), let sizes = approval.sizes else { return false }
        return sizes.count == 12 && sizes.keys.filter { $0.hasPrefix("japanese/") }.count == 9 &&
            sizes[encoderName] != nil && sizes["japanese/sys.dic"] != nil &&
            Set(sizes.keys) == Set(approval.hashes.keys.filter { !$0.hasSuffix(".mtv") }) &&
            sizes.values.allSatisfy { (1...270_000_000).contains($0) } && sizes.values.reduce(0, +) <= 270_000_000
    }()

    typealias Progress = @Sendable (Double) -> Void
    typealias Fetch = @Sendable (URL, Int, URL, @escaping Progress) async throws -> Void

    // Only static model data leaves GitHub. No network manifest, user identifier or auth.
    func download(encoder: Bool, japanese: Bool, report: @escaping Progress,
                  fetch: Fetch = NeuTransfer.fetch) async throws -> any NeuRuntime {
        guard Self.available, Self.downloadEnabled, !transferring,
              let sizes = try Self.approved().sizes else { throw NeuError.unavailable }
        transferring = true
        defer { transferring = false }
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appending(path: "Neu-" + UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let existing = try? resolve()
        let paths = sizes.keys.sorted().filter { path in
            if path == Self.encoderName { return encoder || existing?.hasEncoder == true }
            if path.hasPrefix("japanese/") { return japanese || existing?.languages.contains("ja") == true }
            return true
        }
        var missing = [String]()
        for path in paths {
            let file = folder.appending(path: path)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let installed = root.appending(path: "models").appending(path: path)
            if existing != nil, manager.fileExists(atPath: installed.path) {
                try manager.copyItem(at: installed, to: file)
            } else { missing.append(path) }
        }
        let total = missing.compactMap { sizes[$0] }.reduce(0, +)
        var done = 0
        for path in missing {
            try Task.checkCancellation()
            guard let size = sizes[path] else { throw NeuError.unavailable }
            let url = Self.release.appendingPathComponent(path.replacingOccurrences(of: "/", with: "-"))
            let output = folder.appending(path: path)
            try await fetch(url, size, output) { [done] fraction in
                report((Double(done) + fraction * Double(size)) / Double(total))
            }
            guard try output.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else { throw NeuError.unavailable }
            done += size
        }
        try Task.checkCancellation()
        return try load(importing: folder)
    }

    func remove() throws {
        guard !transferring else { throw NeuError.unavailable }
        cached = nil
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func resolve(importing source: URL? = nil) throws -> any NeuRuntime {
        guard source == nil || !transferring else { throw NeuError.unavailable }
        return try load(importing: source)
    }

    private func load(importing source: URL?) throws -> any NeuRuntime {
        #if canImport(NeuTTS) && os(iOS) && !targetEnvironment(macCatalyst)
        if source == nil, let cached { return cached }
        guard Self.available,
              let frontend = Bundle(identifier: "com.neuphonic.NeuTTS")?.url(forResource: "neutts-data", withExtension: nil)
        else { throw NeuError.unavailable }
        let approval = try Self.approved()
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
                // Both directories are on the same volume. A failed exchange leaves
                // the previous tree untouched. The defer above removes the old tree.
                guard renamex_np(installed.path, staging.path, UInt32(RENAME_SWAP)) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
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

private final class NeuTransfer: NSObject, URLSessionDownloadDelegate, Sendable {
    let size: Int
    let progress: NeuInstall.Progress

    init(size: Int, progress: @escaping NeuInstall.Progress) {
        self.size = size
        self.progress = progress
    }

    static func fetch(_ url: URL, _ size: Int, _ output: URL, _ progress: @escaping NeuInstall.Progress) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 1200
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (file, reply) = try await session.download(from: url, delegate: NeuTransfer(size: size, progress: progress))
        defer { try? FileManager.default.removeItem(at: file) }
        try Task.checkCancellation()
        guard (reply as? HTTPURLResponse)?.statusCode == 200, allowed(reply.url),
              reply.expectedContentLength == -1 || reply.expectedContentLength == Int64(size)
        else { throw URLError(.badServerResponse) }
        try FileManager.default.moveItem(at: file, to: output)
    }

    static func allowed(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.port == nil, url.user == nil, url.password == nil,
              let host = url.host else { return false }
        return ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(host)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(Self.allowed(request.url) ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > size || totalBytesExpectedToWrite > size { downloadTask.cancel(); return }
        progress(Double(totalBytesWritten) / Double(size))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
