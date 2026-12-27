import Foundation
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// OpenClaw mcp.app.formResource upload payload. This type holds bytes only
/// for the duration of the user's selection and upload confirmation.
struct OpenClawQuestionUpload: Sendable {
    typealias JSON = BighelpJSONValue
    static let maximumBytes = 5 * 1024 * 1024
    private(set) var files: [[String: JSON]] = []
    private(set) var bytes = 0
    var names: [String] {
        files.compactMap { ($0["relativePath"] ?? $0["name"])?.string }
    }

    init(urls: [URL], directories: Bool, accept: [String]) throws {
        guard (1...64).contains(urls.count), urls.allSatisfy(\.isFileURL) else {
            throw WorkspaceClientError.invalidRequest
        }
        var visited = 0
        for url in urls {
            #if canImport(Darwin)
            let acquired = url.startAccessingSecurityScopedResource()
            defer { if acquired { url.stopAccessingSecurityScopedResource() } }
            #endif
            let properties = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard properties.isSymbolicLink != true, properties.isDirectory == directories else {
                throw WorkspaceClientError.invalidRequest
            }
            if directories {
                var failed = false
                guard let items = FileManager.default.enumerator(at: url,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants],
                    errorHandler: { _, _ in failed = true; return false }) else { throw WorkspaceClientError.invalidRequest }
                let prefix = url.standardizedFileURL.pathComponents
                let previous = files.count
                for case let child as URL in items {
                    visited += 1
                    guard visited <= 2048 else { throw WorkspaceClientError.capacityExceeded }
                    let parts = child.standardizedFileURL.pathComponents
                    let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    guard parts.starts(with: prefix), parts.count > prefix.count, values.isSymbolicLink != true else {
                        throw WorkspaceClientError.invalidRequest
                    }
                    if values.isDirectory == true { continue }
                    let path = ([url.lastPathComponent] + parts.dropFirst(prefix.count)).joined(separator: "/")
                    try add(child, relativePath: path, accept: accept)
                }
                guard !failed, files.count > previous else { throw WorkspaceClientError.invalidRequest }
            } else {
                try add(url, relativePath: nil, accept: accept)
            }
        }
        guard Set(names).count == files.count else { throw WorkspaceClientError.invalidRequest }
    }

    private mutating func add(_ url: URL, relativePath: String?, accept: [String]) throws {
        try Task.checkCancellation()
        var url = url
        #if canImport(Darwin)
        url.removeAllCachedResourceValues() // a cached size would misreport a file that changed
        #endif
        let name = url.lastPathComponent
        let path = relativePath ?? name
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              (1...255).contains(name.utf8.count), path.utf8.count <= 2048, !path.contains("\\"),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              path.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }) else {
            throw WorkspaceClientError.invalidRequest
        }
        let remaining = Self.maximumBytes - bytes
        guard files.count < 64, let size = attributes.fileSize, (0...remaining).contains(size) else {
            throw WorkspaceClientError.capacityExceeded
        }
        #if canImport(UniformTypeIdentifiers)
        let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        #else
        let type = "application/octet-stream"
        #endif
        guard Self.accepts(name, mimeType: type, accept: accept) else { throw WorkspaceClientError.invalidRequest }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: remaining + 1) ?? Data()
        guard data.count == size else { throw WorkspaceClientError.invalidRequest }
        var file: [String: JSON] = [
            "name": .string(name), "mimeType": .string(type), "content": .string(data.base64EncodedString())
        ]
        if let relativePath { file["relativePath"] = .string(relativePath) }
        files.append(file)
        bytes += size
    }

    static func accepts(_ name: String, mimeType: String, accept: [String]) -> Bool {
        accept.isEmpty || accept.contains { value in
            let rule = value.lowercased()
            if rule.hasPrefix(".") { return name.lowercased().hasSuffix(rule) }
            if rule.hasSuffix("/*") { return mimeType.lowercased().hasPrefix(rule.dropLast()) }
            return mimeType.lowercased() == rule
        }
    }

    static func uris(_ result: JSON, multiple: Bool) throws -> [String] {
        guard let rows = result.object?["resources"]?.array,
              (1...(multiple ? 64 : 1)).contains(rows.count) else { throw WorkspaceClientError.invalidResponse }
        let picked = try rows.map { row in
            guard let uri = row.object?["uri"]?.string, validURI(uri) else { throw WorkspaceClientError.invalidResponse }
            return uri
        }
        guard Set(picked).count == picked.count, try JSONEncoder().encode(picked).count <= 10_000 else {
            throw WorkspaceClientError.invalidResponse
        }
        return picked
    }

    static func validURI(_ text: String) -> Bool {
        guard text.utf8.count <= 10_000, let url = URL(string: text), url.scheme != nil,
              url.user == nil, url.password == nil else { return false }
        return !text.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains)
    }
}
