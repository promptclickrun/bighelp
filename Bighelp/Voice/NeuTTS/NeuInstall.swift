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
        // Recover verified components even when one missing file invalidates the runtime.
        let approval = try Self.approved()
        let models = root.appending(path: "models")
        var valid = Set<String>()
        for (path, size) in sizes {
            try Task.checkCancellation()
            let file = models.appending(path: path)
            guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  info.isRegularFile == true, info.isSymbolicLink != true, info.fileSize == size,
                  file.resolvingSymlinksInPath().path.hasPrefix(models.resolvingSymlinksInPath().path + "/"),
                  let data = try? Data(contentsOf: file, options: .mappedIfSafe),
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == approval.hashes[path]
            else { continue }
            valid.insert(path)
        }
        let keepJapanese = japanese || sizes.keys.filter { $0.hasPrefix("japanese/") }.allSatisfy(valid.contains)
        var missing = [String]()
        for path in sizes.keys.sorted() {
            if path == Self.encoderName && !encoder && !valid.contains(path) { continue }
            if path.hasPrefix("japanese/") && !keepJapanese { continue }
            let file = folder.appending(path: path)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if valid.contains(path) {
                try manager.copyItem(at: models.appending(path: path), to: file)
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

    func prepare(encoder: Bool, japanese: Bool, report: @escaping Progress) async throws -> any NeuRuntime {
        cached = nil
        if let runtime = try? resolve(), !encoder || runtime.hasEncoder, !japanese || runtime.languages.contains("ja") {
            return runtime
        }
        try Task.checkCancellation()
        return try await download(encoder: encoder, japanese: japanese, report: report)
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

// Share one anonymous session across the pack. Registration and cancellation
// can race. Only the serial delegate queue writes each file and finishes its task.
final class NeuTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class Writer {
        let size: Int
        let progress: NeuInstall.Progress
        let handle: FileHandle
        var received = 0
        var completion: CheckedContinuation<Void, Error>?

        init(size: Int, output: URL, progress: @escaping NeuInstall.Progress) throws {
            self.size = size
            self.progress = progress
            try Data().write(to: output, options: .withoutOverwriting)
            handle = try FileHandle(forWritingTo: output)
        }
    }

    private static let delegate = NeuTransfer()
    private let lock = NSLock()
    private var writers = [Int: Writer]()
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 1200
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }()

    static func fetch(_ url: URL, _ size: Int, _ output: URL, _ progress: @escaping NeuInstall.Progress) async throws {
        let writer = try Writer(size: size, output: output, progress: progress)
        let task = session.dataTask(with: url)
        let id = task.taskIdentifier
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                writer.completion = continuation
                delegate.lock.withLock { delegate.writers[id] = writer }
                if Task.isCancelled { task.cancel() } else { task.resume() }
            }
        } onCancel: {
            if delegate.lock.withLock({ delegate.writers[id] != nil }) { task.cancel() }
        }
    }

    static func allowed(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.port == nil, url.user == nil, url.password == nil,
              let host = url.host else { return false }
        return ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(host)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(Self.allowed(task.originalRequest?.url) && Self.allowed(request.url) ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        // TinyASR uses a commit-pinned raw URL. Never follow redirects for it.
        let raw = response.url?.host == "raw.githubusercontent.com" &&
            response.url?.scheme == "https" && response.url == dataTask.originalRequest?.url
        guard let writer = lock.withLock({ writers[dataTask.taskIdentifier] }),
              (response as? HTTPURLResponse)?.statusCode == 200, raw || Self.allowed(response.url),
              response.expectedContentLength == -1 || response.expectedContentLength == Int64(writer.size)
        else { completionHandler(.cancel); return }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let writer = lock.withLock({ writers[dataTask.taskIdentifier] }),
              data.count <= writer.size - writer.received else { dataTask.cancel(); return }
        do {
            try writer.handle.write(contentsOf: data)
            writer.received += data.count
            writer.progress(Double(writer.received) / Double(writer.size))
        } catch { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let writer = lock.withLock({ writers.removeValue(forKey: task.taskIdentifier) }) else { return }
        do {
            try writer.handle.close()
            if let error { throw error }
            guard writer.received == writer.size else { throw URLError(.badServerResponse) }
            writer.completion?.resume()
        } catch { writer.completion?.resume(throwing: error) }
    }
}
