import Foundation
import UIKit

/// Demo mode's computer for browser previews: answers as the plugin does (docs/BROWSER_PREVIEWS.md › Routes), with
/// made-up pages drawn here. `-test-browser-live` shows a page of a running turn in the demo chat, and
/// `-test-browser-private` the same for a page that stays text.
@MainActor
final class DemoBrowserPreviewsClient: BrowserPreviewsClient {
    static let shared = DemoBrowserPreviewsClient()

    nonisolated static let resultID = "r_" + String(repeating: "7", count: 32)
    nonisolated static let liveTarget = BrowserLiveTarget(agentID: "finance", sessionID: "demo-finance",
                                                          turnID: "demo-browser-turn", toolCallID: "demo-browser-call")
    private(set) var calls: [(operation: BrowserPreviewsOperation, payload: [String: BighelpJSONValue])] = []
    private var frame = 0

    func perform(_ operation: BrowserPreviewsOperation,
                 payload: [String: BighelpJSONValue]) async throws -> [String: BighelpJSONValue] {
        calls.append((operation, payload))
        switch operation {
        case .picture:
            guard payload["resultId"]?.string == Self.resultID else {
                throw WorkspaceClientError.rejected(code: "result_not_found")
            }
            return ["resultId": .string(Self.resultID), "jpeg": .string(Self.page("Gion House", color: .systemBrown))]
        case .live:
            guard payload["sessionId"]?.string == Self.liveTarget.sessionID,
                  payload["toolCallId"]?.string == Self.liveTarget.toolCallID else { return ["state": .string("ended")] }
            if ProcessInfo.processInfo.arguments.contains("-test-browser-private") {
                return ["state": .string("live"), "title": .string(""), "host": .string("hotels.example"), "frameId": .null]
            }
            frame += 1
            return ["state": .string("live"), "title": .string("Kyoto stays near Gion"), "host": .string("hotels.example"),
                    "frameId": .string(String(format: "%016x", frame)),
                    "jpeg": .string(Self.page("Kyoto stays · \(frame)", color: .systemTeal))]
        }
    }

    private static func page(_ title: String, color: UIColor) -> String {
        let size = CGSize(width: 640, height: 400)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.6) { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: size.width, height: 210))
            (title as NSString).draw(at: CGPoint(x: 28, y: 236), withAttributes: [
                .font: UIFont.boldSystemFont(ofSize: 44), .foregroundColor: UIColor.black])
            UIColor.systemGray4.setFill()
            for row in 0..<2 { context.fill(CGRect(x: 28, y: 312 + CGFloat(row) * 32, width: 520 - CGFloat(row) * 140, height: 16)) }
        }.base64EncodedString()
    }
}

extension ChatView {
    /// The demo chat has no Hermes turn to follow: a launch argument stands in for one.
    var demoBrowserLiveTarget: BrowserLiveTarget? {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-test-browser-live"),
              model.conversationID == DemoBrowserPreviewsClient.liveTarget.sessionID else { return nil }
        return DemoBrowserPreviewsClient.liveTarget
        #else
        return nil
        #endif
    }
}

#if DEBUG
extension ConversationFixtures {
    /// `-test-browser-results`: a page and a comparison the agent kept, each under its own answer.
    @MainActor
    static var browserResultsPreview: SessionRecord {
        let agent = TimelineSender.agent(id: "finance", snapshot: .init(name: "Avery Park"))
        let person = TimelineSender.user(snapshot: .init(name: "You"))
        func card(_ result: [String: BighelpJSONValue], fallback: String) -> String {
            var document: [String: BighelpJSONValue] = [
                "schema": .string("loopdy.card"), "version": .integer(1), "title": result["title"] ?? .null,
                "spoken_summary": result["title"] ?? .null, "data_sources": .array([]), "root": .string("browser_result"),
                "elements": .object(["browser_result": .object([
                    "type": .string("text"), "children": .array([]),
                    "props": .object(["value": .object(["literal": .string(fallback)])]),
                    "browser_result": .object(result)])]),
            ]
            let hash = HTMLAppHash.sha256(Data(fallback.utf8))
            document["content_hash"] = .string(hash)
            document["card_id"] = .string(String(hash.prefix(32)))
            document["origin"] = .string("live")
            document["created_at"] = .string("2026-12-28T10:00:00Z")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let json = (try? encoder.encode(BighelpJSONValue.object(document))) ?? Data()
            return "```\(ChatCardMessageProjection.fenceLanguage)\n" + String(decoding: json, as: UTF8.self) + "\n```"
        }
        let house = card([
            "result_id": .string(DemoBrowserPreviewsClient.resultID), "title": .string("Gion House"),
            "host": .string("hotels.example"), "url": .string("https://hotels.example/kyoto/gion"),
            "summary": .string("Quiet, two minutes from the river."), "picture": .boolean(true),
            "saved_at": .string("2026-12-28T10:00:00Z"),
        ], fallback: "Gion House\nhotels.example\nQuiet, two minutes from the river.")
        let stays = card([
            "result_id": .string("r_" + String(repeating: "8", count: 32)), "title": .string("Two more to compare"),
            "host": .string("hotels.example"), "picture": .boolean(false), "saved_at": .string("2026-12-28T10:05:00Z"),
            "items": .array([
                .object(["title": .string("Pontocho Inn"), "detail": .string("¥14,500 a night"),
                         "url": .string("https://hotels.example/pontocho")]),
                .object(["title": .string("River View"), "url": .string("https://stays.example/river")]),
            ]),
        ], fallback: "Two more to compare\nhotels.example\nPontocho Inn — ¥14,500 a night\nRiver View")
        return SessionRecord(id: "demo-finance", kind: .direct, agentIDs: ["finance"], title: "Kyoto", items: [
            TimelineItem(id: "browser-q1", role: .human, sender: person, content: .message("Find us a quiet place in Gion."),
                         metadata: .init(sourceOrder: 1)),
            TimelineItem(id: "browser-a1", role: .assistant, sender: agent,
                         content: .message("**Gion House** fits best. Breakfast costs extra.\n\n" + house),
                         metadata: .init(sourceOrder: 10)),
            TimelineItem(id: "browser-q2", role: .human, sender: person, content: .message("Anything cheaper?"),
                         metadata: .init(sourceOrder: 20)),
            TimelineItem(id: "browser-a2", role: .assistant, sender: agent,
                         content: .message("Two, both a longer walk.\n\n" + stays), metadata: .init(sourceOrder: 30)),
        ], hasAcceptedMessage: true)
    }
}
#endif
