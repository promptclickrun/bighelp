import Foundation

enum VoiceRoutePolicy {
    @TaskLocal static var requiresSelectedVoice = false
}

/// One ledger per submission. Both transports project deltas into cumulative message snapshots.
/// A terminal snapshot may reuse an earlier segment, even with a different message ID.
struct ReplySpeechLedger {
    private var accepted = Set<String>()
    private var remaining = 20_000

    mutating func consume(_ text: String, sealed: Bool) -> [String] {
        guard remaining > 0, accepted.count < 128, text.utf8.count <= 131_072,
              sealed || text.count >= 320 || text.contains(where: { ".!?。！？".contains($0) }),
              !ChatSilentReply.mayBecomeMarker(text),
              !text.localizedCaseInsensitiveContains("<think"), !text.localizedCaseInsensitiveContains("<analysis"),
              !text.localizedCaseInsensitiveContains("<tool"), !text.localizedCaseInsensitiveContains("<reason"),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") else { return [] }
        let projection = ChatCardMessageProjection(source: text, role: .assistant, isStreaming: !sealed)
        let prose = projection.segments.compactMap { segment -> String? in
            guard case .markdown(let document) = segment else { return nil }
            return ChatCardMessageProjection(document: document).spokenText
        }.joined(separator: " ")
        var rest = prose[...]
        var chunks = [String]()
        while !rest.isEmpty, remaining > 0, accepted.count < 128 {
            rest = rest.drop(while: { $0.isWhitespace })
            guard !rest.isEmpty else { break }
            let window = rest.prefix(320)
            let end: String.Index
            if let punctuation = window.indices.first(where: {
                ".!?。！？".contains(window[$0]) &&
                    (rest.index(after: $0) == rest.endIndex || rest[rest.index(after: $0)].isWhitespace)
            }) {
                end = rest.index(after: punctuation)
            } else if window.endIndex < rest.endIndex {
                end = window.lastIndex(where: { $0.isWhitespace }) ?? window.endIndex
            } else if sealed {
                end = rest.endIndex
            } else { break }
            let chunk = rest[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            rest = rest[end...]
            let key = chunk.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
            guard !key.isEmpty, accepted.insert(key).inserted else { continue }
            chunks.append(String(chunk.prefix(remaining)))
            remaining -= chunk.count
        }
        return chunks
    }
}

/// Serialize synthesis and playback. Cancelling also invalidates any queued work.
@MainActor
final class ReplySpeechStream {
    private var ledger = ReplySpeechLedger()
    private var pending = [String]()
    private var worker: Task<Void, Never>?
    private var stopped = false
    private(set) var failure: Error?
    private let speak: @MainActor (String) async throws -> Void
    private let busy: @MainActor (Bool) -> Void

    init(busy: @escaping @MainActor (Bool) -> Void,
         speak: @escaping @MainActor (String) async throws -> Void) {
        self.busy = busy
        self.speak = speak
    }

    func append(_ text: String, sealed: Bool) {
        guard !stopped else { return }
        pending += ledger.consume(text, sealed: sealed)
        guard worker == nil, !pending.isEmpty else { return }
        busy(true)
        worker = Task { [weak self] in
            guard let self else { return }
            while !self.stopped, !self.pending.isEmpty {
                do {
                    let chunk = self.pending.removeFirst()
                    try await VoiceRoutePolicy.$requiresSelectedVoice.withValue(true) { try await self.speak(chunk) }
                }
                catch {
                    guard !self.stopped else { return }
                    self.failure = error
                    self.stopped = true
                    self.pending.removeAll()
                }
            }
            self.worker = nil
            if !Task.isCancelled { self.busy(false) }
        }
    }

    func drain() async throws {
        await worker?.value
        if let failure { throw failure }
    }

    func cancel() {
        stopped = true
        pending.removeAll()
        worker?.cancel()
        worker = nil
    }
}
