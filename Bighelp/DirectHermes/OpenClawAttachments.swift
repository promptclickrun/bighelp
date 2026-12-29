import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
import ImageIO
#endif

/// Local staging only. The token pasted into a draft is never a host path.
struct OpenClawAttachment {
    @TaskLocal static var currentSubmission: UUID?
    let submission: String
    let path: String
    let name: String
    let mime: String
    let data: Data
    var reference: String? { mime.hasPrefix("image/") ? nil : "@file:\"\(path)\"" }
    var payload: BighelpJSONValue {
        .object(["type": .string(mime.hasPrefix("image/") ? "image" : "file"),
                 "mimeType": .string(mime), "fileName": .string(name),
                 "content": .string(data.base64EncodedString())])
    }
}

extension OpenClawSession {
    /// A file over 8 MB is on the computer already: the plugin took it in pieces and put it in the bot's
    /// folder. Hermes takes such a file by its path and answers with its reference. So does this; the
    /// reference stays in the message, and the bot reads the file where it is.
    static func inPlace(_ path: String) throws -> JSON {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard path.hasPrefix("/"), (2...4_096).contains(path.utf8.count), let name = parts.last,
              !parts.dropFirst().contains(where: { ["", ".", ".."].contains($0) }),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let quote = ["\"", "'", "`"].first(where: { !path.contains($0) }) else {
            throw DirectHermesError.invalidResponse
        }
        // The file's name is the one it has on disk: the plugin numbers a second file of one name.
        return .object(["attached": .boolean(true), "uploaded": .boolean(false), "path": .string(path),
                        "name": .string(name), "ref_path": .string(path), "ref_text": .string("@file:" + quote + path + quote)])
    }

    func stage(_ method: String, _ p: Object) async throws -> JSON {
        if method == "file.attach", p["data_url"] == nil, let path = p["path"]?.string { return try Self.inPlace(path) }
        guard let submission = OpenClawAttachment.currentSubmission?.uuidString.lowercased() else {
            throw DirectHermesError.invalidResponse
        }
        staged.removeAll { $0.submission != submission }
        if method == "pdf.attach" {
            guard let source = staged.last, source.path == p["path"]?.string, source.mime == "application/pdf",
                  let first = p["first_page"]?.integer, let last = p["last_page"]?.integer,
                  first > 0, last >= first, last - first < 25 else { throw DirectHermesError.invalidResponse }
            let pages = try await Task.detached { try source.render(first...last) }.value
            guard staged.last?.path == source.path else { throw DirectHermesError.notConnected }
            staged.removeLast()
            guard (staged + pages).reduce(0, { $0 + $1.data.count }) <= 16_777_216 else {
                throw DirectHermesError.messageTooLarge
            }
            staged += pages
            let receipts: [JSON] = pages.enumerated().map { index, page in
                .object(["page": .integer(first + index), "path": .string(page.path), "name": .string(page.name)])
            }
            return .object(["attached": .boolean(true), "filename": .string(source.name),
                "pages": .array(receipts), "pages_attached": .integer(pages.count), "count": .integer(staged.count),
                "text": .string("[User attached PDF: \(source.name) (\(pages.count) page(s))]")])
        }
        let image = method == "image.attach_bytes"
        guard let name = p[image ? "filename" : "name"]?.string,
              !name.isEmpty, !name.contains("/"), !name.contains("\\"), !name.contains("\""),
              ![".", ".."].contains(name), name.utf8.count <= 180 else { throw DirectHermesError.invalidResponse }
        let data: Data
        let mime: String
        if image {
            guard let encoded = p["content_base64"]?.string, let bytes = Data(base64Encoded: encoded) else {
                throw DirectHermesError.invalidResponse
            }
            data = bytes
            if bytes.starts(with: [0x89, 0x50, 0x4e, 0x47]) { mime = "image/png" }
            else if bytes.starts(with: [0xff, 0xd8]) { mime = "image/jpeg" }
            else if bytes.starts(with: "GIF8".utf8) { mime = "image/gif" }
            else if bytes.dropFirst(8).starts(with: "WEBP".utf8) { mime = "image/webp" }
            else { throw DirectHermesError.rpcRejected(code: 4002) }
        } else {
            guard let url = p["data_url"]?.string, url.hasPrefix("data:"),
                  let split = url.range(of: ";base64,"), let bytes = Data(base64Encoded: String(url[split.upperBound...])) else {
                throw DirectHermesError.invalidResponse
            }
            data = bytes
            mime = String(url[..<split.lowerBound].dropFirst(5))
        }
        guard !data.isEmpty, staged.count < 32,
              staged.reduce(data.count, { $0 + $1.data.count }) <= 16_777_216 else {
            throw DirectHermesError.messageTooLarge
        }
        let path = "/bighelp/\(UUID().uuidString)/\(name)"
        let file = OpenClawAttachment(submission: submission, path: path, name: name, mime: mime, data: data)
        staged.append(file)
        var receipt: Object = ["attached": .boolean(true), "path": .string(path), "name": .string(name)]
        if let ref = file.reference {
            receipt["ref_path"] = .string(path)
            receipt["ref_text"] = .string(ref)
            receipt["uploaded"] = .boolean(true)
        } else {
            receipt["count"] = .integer(staged.count)
            receipt["bytes"] = .integer(data.count)
        }
        return .object(receipt)
    }
}

extension OpenClawAttachment {
    func render(_ range: ClosedRange<Int>) throws -> [Self] {
        #if canImport(CoreGraphics)
        guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider),
              !document.isEncrypted, range.upperBound <= document.numberOfPages else {
            throw DirectHermesError.invalidResponse
        }
        var total = 0
        return try range.map { index in
            guard let page = document.page(at: index) else { throw DirectHermesError.invalidResponse }
            let box = page.getBoxRect(.cropBox)
            guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else {
                throw DirectHermesError.invalidResponse
            }
            let scale = min(2, 1536 / max(box.width, box.height))
            let width = max(1, Int(box.width * scale)), height = max(1, Int(box.height * scale))
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            let output = NSMutableData()
            guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let destination = CGImageDestinationCreateWithData(output as CFMutableData, "public.png" as CFString, 1, nil) else {
                throw DirectHermesError.invalidResponse
            }
            bitmap.setFillColor(gray: 1, alpha: 1)
            bitmap.fill(rect)
            bitmap.concatenate(page.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
            bitmap.drawPDFPage(page)
            guard let image = bitmap.makeImage() else { throw DirectHermesError.invalidResponse }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw DirectHermesError.invalidResponse }
            total += output.length
            guard total <= 16_777_216 else { throw DirectHermesError.messageTooLarge }
            let name = "page-\(index).png"
            return Self(submission: submission, path: "/bighelp/\(UUID().uuidString)/\(name)",
                        name: name, mime: "image/png", data: output as Data)
        }
        #else
        throw DirectHermesError.invalidResponse
        #endif
    }
}
