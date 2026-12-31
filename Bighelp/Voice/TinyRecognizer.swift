import Foundation
internal import CTinyASR

/// All access, including release, is confined to one stream worker.
final class TinyRecognizer {
    enum Failure: Error { case model, recognition }
    private let models: OpaquePointer
    private let session: OpaquePointer
    private var committed = ""
    private var preview = ""
    private(set) var endpoint = false

    init(asr: URL, vad: URL, language: String) throws {
        guard tinyasr_version() == 10,
              let models = tinyasr_load_file(asr.path, vad.path, nil, 0) else { throw Failure.model }
        guard let session = tinyasr_session_new(models, language, nil, 0, 1, nil, 0) else {
            tinyasr_free(models)
            throw Failure.model
        }
        self.models = models
        self.session = session
    }

    deinit {
        tinyasr_session_free(session)
        tinyasr_free(models)
    }

    private struct Event: Decodable {
        struct Word: Decodable {
            let text: String
            let join: Bool?
        }
        let type: String
        let words, open, tail: [Word]?
        let p: Double?
    }

    private func consume(_ pointer: UnsafePointer<CChar>?) throws {
        guard let pointer else { throw Failure.recognition }
        let events = try JSONDecoder().decode([Event].self, from: Data(bytes: pointer, count: strlen(pointer)))
        func append(_ words: [Event.Word], to text: inout String) {
            for word in words {
                if !text.isEmpty && word.join != true { text += " " }
                text += word.text
            }
        }
        for event in events {
            switch event.type {
            case "replace", "commit":
                if event.type == "replace" { committed = "" }
                append(event.words ?? [], to: &committed)
                preview = committed
            case "partial":
                preview = committed
                append((event.open ?? []) + (event.tail ?? []), to: &preview)
            case "eou":
                if (event.p ?? 0) > 0.5 { endpoint = true }
            default: break
            }
        }
    }

    func push(_ samples: [Float]) throws -> String {
        try consume(tinyasr_session_push(session, samples, samples.count))
        return preview
    }

    func finish() throws -> String {
        try consume(tinyasr_session_finish(session))
        return committed
    }
}
